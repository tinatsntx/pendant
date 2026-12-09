import Foundation
import PendantCore

/// Builds a recording list and exports playable audio from an open PendantCore archive.
public struct RecordingIndex: Sendable {
    /// Results of a completed refresh, newest recordings first.
    public struct Snapshot: Sendable {
        public let recordings: [Recording]
        /// Includes issues in scopes with no playable recordings.
        public let issues: [RecordingIssue]
    }

    package enum IndexProgress: Equatable, Sendable {
        case readingLedger(entries: Int)
        case checkingPages(checked: Int, total: Int)
    }

    private let source: LedgerReader
    let pages: ArchivePages
    private let derivedRoot: URL
    private let maximumGap: TimeInterval

    /// Uses the caller's open archive. The derived directory is created on demand.
    /// The maximum gap is measured between consecutive page timestamps in seconds.
    public init(archive: Archive, derivedRoot: URL, maximumGap: TimeInterval = 30) throws {
        try self.init(source: LedgerReader(archive), derivedRoot: derivedRoot, maximumGap: maximumGap)
    }

    // Capture only the archive's read-only bridge for the UI's background indexing task.
    package static func loader(archive: Archive, derivedRoot: URL,
                               maximumGap: TimeInterval) -> @Sendable () throws -> RecordingIndex {
        let source = LedgerReader(archive)
        return { try RecordingIndex(source: source, derivedRoot: derivedRoot, maximumGap: maximumGap) }
    }

    private init(source: LedgerReader, derivedRoot: URL, maximumGap: TimeInterval) throws {
        guard source.root.isFileURL, derivedRoot.isFileURL, maximumGap.isFinite, maximumGap >= 0 else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        self.source = source
        self.pages = ArchivePages(root: source.root.resolvingSymlinksInPath().standardizedFileURL, source: source)
        self.derivedRoot = derivedRoot.standardizedFileURL
        self.maximumGap = maximumGap
        _ = try workingDirectory()
    }

    /// Scan verified ledger entries. This call performs blocking file I/O.
    /// The optional callback reports the number of verified entries examined.
    public func refresh(progress: ((Int) -> Void)? = nil) throws -> Snapshot {
        try refresh(reporting: nil, progress: progress)
    }

    package func refresh(reporting: @escaping (IndexProgress) -> Void) throws -> Snapshot {
        try refresh(reporting: reporting, progress: nil)
    }

    private func refresh(reporting: ((IndexProgress) -> Void)?, progress: ((Int) -> Void)?) throws -> Snapshot {
        reporting?(.readingLedger(entries: 0))
        let directory = try workingDirectory()
        let cacheDirectory = directory.appending(path: "page-index", directoryHint: .isDirectory)
        guard try resolvedDestination(cacheDirectory).path == cacheDirectory.path else { throw AudioError.unsafeLocation }
        let legacyURL = directory.appending(path: "index.json")
        let legacy = readCache(at: legacyURL)
        var entries: [LedgerEntry] = []
        try source.forEachEntry {
            try Task.checkCancellation()
            guard $0.verified else { return }
            entries.append($0)
            if entries.count.isMultiple(of: 256) { reporting?(.readingLedger(entries: entries.count)) }
        }
        entries.sort { lhs, rhs in
            (lhs.scope.device, lhs.scope.session, lhs.scope.epoch, lhs.index) <
                (rhs.scope.device, rhs.scope.session, rhs.scope.epoch, rhs.index)
        }

        reporting?(.checkingPages(checked: 0, total: entries.count))
        var grouping = RecordingGroups(root: pages.root, maximumGap: maximumGap)
        var start = entries.startIndex
        while start < entries.endIndex {
            let batch = CacheBatch(entries[start])
            let end = entries[start...].firstIndex { !batch.contains($0) } ?? entries.endIndex
            let cacheURL = cacheDirectory.appending(path: batch.filename)
            let saved = readCache(at: cacheURL)?.pages ?? [:]
            var verified: [String: CachedPage] = [:]
            for offset in start..<end {
                try Task.checkCancellation()
                let entry = entries[offset]
                do {
                    if let remote = try source.archive.offloadedPage(entry) {
                        grouping.add(entry, result: remote.audioOutcome, inCloud: true)
                        report(offset + 1)
                        continue
                    }
                    let result = try pages.withPage(entry) { handle, stamp in
                        let hit = saved[entry.rawPath] ?? legacy?.pages[entry.rawPath]
                        if let hit, hit.sha256 == entry.sha256, hit.stamp == stamp { return hit }
                        let page = try pages.verifiedPage(entry, handle: handle, stamp: stamp)
                        return CachedPage(sha256: entry.sha256, stamp: stamp, page: page)
                    }
                    verified[entry.rawPath] = result
                    grouping.add(entry, result: result.outcome(for: entry))
                } catch let failure as ArchivePages.ReadFailure {
                    grouping.add(entry, result: .issue(failure.reason))
                } catch {
                    grouping.add(entry, result: .issue(.unreadablePage))
                }
                if offset == 0 || (offset + 1).isMultiple(of: 64) || offset + 1 == entries.count {
                    report(offset + 1)
                }
            }
            let changes = verified.filter { saved[$0.key] != $0.value }
            try saveCheckpoint(changes, at: cacheURL)
            start = end
        }
        try Task.checkCancellation()
        // Remove only the old derived cache, once all reusable pages are in checkpoint files.
        if legacy != nil { try? FileManager.default.removeItem(at: legacyURL) }
        return grouping.finish()

        func report(_ count: Int) {
            reporting?(.checkingPages(checked: count, total: entries.count))
            progress?(count)
        }
    }

    // The list and transcription can index concurrently. A scan with an older ledger snapshot
    // must keep checkpoints already saved by the other scan.
    private static let checkpointLock = NSLock()

    private func saveCheckpoint(_ changes: [String: CachedPage], at url: URL) throws {
        guard !changes.isEmpty else { return }
        try Self.checkpointLock.withLock {
            var merged = readCache(at: url)?.pages ?? [:]
            merged.merge(changes) { _, current in current }
            let cache = Cache(version: Cache.current, interpretation: FlashPage.interpretationRevision, pages: merged)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(cache).write(to: url, options: .atomic)
        }
    }

    private func readCache(at url: URL) -> Cache? {
        guard let attributes = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(Cache.self, from: data), cache.version == Cache.current,
              cache.interpretation == FlashPage.interpretationRevision else {
            return nil
        }
        return cache
    }

    /// Reads and rehashes the requested cloud document, or starts its asynchronous download.
    public func prepareDownload(_ recording: Recording, page: Int) throws -> Bool {
        guard recording.archiveRoot == pages.root, recording.slices.indices.contains(page) else { throw AudioError.incompatibleRecording }
        let entry = recording.slices[page].entry
        guard try source.archive.offloadedPage(entry) != nil else { return true }
        do { _ = try source.archive.verifiedPrimary(entry); return true }
        catch ArchiveOffloadError.downloading { return false }
    }

    /// Explicit playback, transcription and sharing wait for verified cloud pages.
    public func prepareDownload(_ recording: Recording, progress: @MainActor @Sendable (Int) -> Void = { _ in }) async throws {
        guard recording.inICloudDrive else { return }
        for page in 0..<recording.pageCount {
            while true {
                try Task.checkCancellation()
                let ready = try await Task.detached(priority: .userInitiated) {
                    try self.prepareDownload(recording, page: page)
                }.value
                if ready { break }
                try await Task.sleep(for: .seconds(1))
            }
            try Task.checkCancellation()
            await progress(page + 1)
        }
    }

    func workingDirectory() throws -> URL {
        let root = try resolvedDestination(derivedRoot)
        let key = hexDigest(Data(pages.root.path.utf8))
        let directory = try resolvedDestination(root.appending(path: "PendantAudio-\(key)"))
        let path = directory.path
        let archivePath = pages.root.path
        guard archivePath != "/", root.path != archivePath, !root.path.hasPrefix(archivePath + "/"),
              path != archivePath, !path.hasPrefix(archivePath + "/") else {
            throw AudioError.unsafeLocation
        }
        return directory
    }

    // Resolve existing ancestors even when the caller's cache directory does not exist yet.
    private func resolvedDestination(_ url: URL) throws -> URL {
        if FileManager.default.fileExists(atPath: url.path) {
            return url.resolvingSymlinksInPath().standardizedFileURL
        }
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw AudioError.unsafeLocation
        }
        let parent = url.deletingLastPathComponent()
        guard parent.path != url.path else { throw AudioError.unsafeLocation }
        return try resolvedDestination(parent).appending(path: url.lastPathComponent)
    }
}

/// The same ledger page belongs to the same cache file when a later sync adds pages.
private struct CacheBatch {
    private static let size: UInt32 = 128
    private let device: String
    private let epoch: String
    private let number: UInt32

    init(_ entry: LedgerEntry) {
        device = entry.scope.device
        epoch = entry.scope.epoch
        number = entry.index / Self.size
    }

    func contains(_ entry: LedgerEntry) -> Bool {
        entry.scope.device == device && entry.scope.epoch == epoch && entry.index / Self.size == number
    }

    var filename: String {
        let key = "\(device):\(epoch):\(number)"
        return hexDigest(Data(key.utf8)) + ".json"
    }
}

// This bridge calls only Archive's locked forEachEntry and immutable root API.
// The archive owner controls the lifetime of the open ledger.
final class LedgerReader: @unchecked Sendable {
    let archive: Archive
    var root: URL { archive.root }

    init(_ archive: Archive) { self.archive = archive }

    func forEachEntry(_ body: (LedgerEntry) throws -> Void) throws {
        try archive.forEachEntry(body)
    }
}

private extension OffloadedPage {
    var audioOutcome: PageOutcome {
        if classification == .suspectedEncrypted { return .issue(.encryptedPage) }
        guard classification == .audio || classification == .unverified, packetCount > 0 else { return .skipped }
        guard packetTOCs.allSatisfy({ PendantOpus.supports(Data([$0])) }) else { return .issue(.unsupportedPackets) }
        guard let timestampMilliseconds else { return .issue(.malformedPage) }
        return .audio(timestamp: timestampMilliseconds, packets: packetCount)
    }
}

/// Each cached page holds what the parser said about it, so a cache is valid only for the parser revision that built it.
/// A cache from another revision (or from before the revision was recorded, version 1) is ignored and the next refresh
/// re-parses every local page once, through the same hash-checked read a cache miss already takes. Offloaded pages are
/// listed from their receipts and are not downloaded. Each completed batch is saved atomically in the derived cache.
private struct Cache: Codable {
    static let current = 2

    let version: Int
    /// `FlashPage.interpretationRevision` when the cache was built.
    let interpretation: Int
    var pages: [String: CachedPage]
}

private struct CachedPage: Codable, Equatable {
    let sha256: String
    let stamp: ArchivePages.FileStamp
    let classification: PageClassification
    let index: UInt32?
    let session: UInt32?
    let timestampMilliseconds: UInt64?
    let packetCount: Int
    let supportedPackets: Bool

    init(sha256: String, stamp: ArchivePages.FileStamp, page: FlashPage) {
        self.sha256 = sha256
        self.stamp = stamp
        classification = page.classification
        index = page.index
        session = page.session
        timestampMilliseconds = page.timestampMilliseconds
        packetCount = page.frames.count
        supportedPackets = page.frames.allSatisfy(PendantOpus.supports)
    }

    func outcome(for entry: LedgerEntry) -> PageOutcome {
        if classification == .malformed { return .issue(.malformedPage) }
        guard index == entry.index, session == entry.scope.session else { return .issue(.identityMismatch) }
        if classification == .suspectedEncrypted { return .issue(.encryptedPage) }
        guard (classification == .audio || classification == .unverified), packetCount > 0 else { return .skipped }
        guard supportedPackets else { return .issue(.unsupportedPackets) }
        guard let timestampMilliseconds, packetCount <= stamp.size else {
            return .issue(.malformedPage)
        }
        return .audio(timestamp: timestampMilliseconds, packets: packetCount)
    }
}
