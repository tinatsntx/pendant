import Darwin
import Foundation
import PendantCore

/// Builds a recording list and exports playable audio from an open PendantCore archive.
public struct RecordingIndex: Sendable {
    /// Results of a completed refresh, newest recordings first.
    public struct Snapshot: Sendable {
        public let recordings: [Recording]
        /// Includes issues in scopes with no playable recordings.
        public let issues: [RecordingIssue]
        /// Counts by archive folder day, except that undated audio has its
        /// own group even when the archive used a fallback folder.
        public let audioByDay: [String: RecordingDayCoverage]
        /// Pages held under several Bluetooth IDs, whatever is listed.
        public internal(set) var samePages: [SamePages] = []
        /// IDs of recordings saved again in full under a later Bluetooth ID (`markDuplicates`). They stay in `recordings`.
        public internal(set) var duplicates: Set<String> = []
        /// What to list and to transcribe automatically: each recording once.
        public var listedRecordings: [Recording] {
            duplicates.isEmpty ? recordings : recordings.filter { !duplicates.contains($0.id) }
        }
    }

    package enum IndexProgress: Equatable, Sendable {
        case readingLedger(entries: Int)
        case checkingPages(checked: Int, total: Int)
    }

    private let source: LedgerReader
    let pages: ArchivePages
    private let derivedRoot: URL
    private let maximumGap: TimeInterval
    private let bluetoothIDs: BluetoothIDOrder
    // UI, speech and privacy readers need independent snapshots. Keep only one
    // set of scan buffers active per open index, including copies of this value.
    private let scanLock = NSLock()

    /// Uses the caller's open archive. The derived directory is created on demand.
    /// The maximum gap is measured between consecutive page timestamps in seconds.
    /// `bluetoothIDs` decides which of several identical recordings is listed.
    public init(archive: Archive, derivedRoot: URL, maximumGap: TimeInterval = 30,
                bluetoothIDs: BluetoothIDOrder = BluetoothIDOrder()) throws {
        try self.init(source: LedgerReader(archive), derivedRoot: derivedRoot, maximumGap: maximumGap, bluetoothIDs: bluetoothIDs)
    }

    // Capture only the archive's read-only bridge for the UI's background indexing task.
    package static func loader(archive: Archive, derivedRoot: URL,
                               maximumGap: TimeInterval) -> @Sendable () throws -> RecordingIndex {
        let source = LedgerReader(archive)
        let bluetoothIDs = BluetoothIDOrder()
        return { try RecordingIndex(source: source, derivedRoot: derivedRoot, maximumGap: maximumGap, bluetoothIDs: bluetoothIDs) }
    }

    private init(source: LedgerReader, derivedRoot: URL, maximumGap: TimeInterval, bluetoothIDs: BluetoothIDOrder) throws {
        guard source.root.isFileURL, derivedRoot.isFileURL, maximumGap.isFinite, maximumGap >= 0 else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        self.source = source
        self.pages = ArchivePages(root: source.root.resolvingSymlinksInPath().standardizedFileURL, source: source)
        self.derivedRoot = derivedRoot.standardizedFileURL
        self.maximumGap = maximumGap
        self.bluetoothIDs = bluetoothIDs
        _ = try workingDirectory()
    }

    /// Scan verified ledger entries. This call performs blocking file I/O.
    /// The optional callback reports the number of verified entries examined.
    public func refresh(progress: ((Int) -> Void)? = nil) throws -> Snapshot {
        try refresh(reporting: nil, progress: progress)
    }

    /// Before the live archive opens, check only the published ledger rows,
    /// local audio and date receipts. This path never constructs an Archive.
    public static func previewSpans(in root: URL, scope: PageScope, pages range: ClosedRange<UInt32>) throws -> [RecordingPageSpan] {
        guard UInt64(range.upperBound) - UInt64(range.lowerBound) < 4096 else { throw CoreError.storageFailure }
        let reader = try Archive.TranscriptPageReader(in: root)
        var group = RecordingGroups(root: root, maximumGap: 30)
        for index in range {
            let page = try reader.audio(scope: scope, index: index)
            group.add(page.entry, result: .audio(timestamp: page.milliseconds, packets: page.packets))
        }
        try reader.checkMarkers()
        return try checkedPreviewSpans(group.finish())
    }

    /// Check just the pages backing a saved transcript while the complete index
    /// is still opening. These spans are for a local preview, never a recording
    /// list, a transcription input, an export or a complete privacy clock.
    public func previewSpans(scope: PageScope, pages range: ClosedRange<UInt32>) throws -> [RecordingPageSpan] {
        guard UInt64(range.upperBound) - UInt64(range.lowerBound) < 4096,
              try RecordingTime.backfillComplete(in: source.root) else { throw CoreError.storageFailure }
        let cursor = pages.makeCursor()
        var group = RecordingGroups(root: source.root, maximumGap: maximumGap)
        for index in range {
            try Task.checkCancellation()
            guard let entry = try source.archive.committedEntry(scope: scope, index: index),
                  entry.verified, entry.scope == scope, entry.index == index else { throw CoreError.corruptLedger }
            // Use the same digest, packet and date checks as a cache miss. No cloud fetch.
            let (result, _, _) = evaluatePage(entry, saved: [:], legacyPages: nil, cursor: cursor, hasOffloadDir: false)
            guard case .audio = result else { throw CoreError.storageFailure }
            group.add(entry, result: result)
        }
        return try Self.checkedPreviewSpans(group.finish())
    }

    private static func checkedPreviewSpans(_ snapshot: Snapshot) throws -> [RecordingPageSpan] {
        guard snapshot.issues.isEmpty, !snapshot.recordings.isEmpty,
              snapshot.recordings.allSatisfy(\.hasTrustedDate) else { throw CoreError.storageFailure }
        return snapshot.recordings.flatMap(\.pageSpans)
    }

    package func refresh(reporting: @escaping (IndexProgress) -> Void) throws -> Snapshot {
        try refresh(reporting: reporting, progress: nil)
    }

    private func refresh(reporting: ((IndexProgress) -> Void)?, progress: ((Int) -> Void)?) throws -> Snapshot {
        try Task.checkCancellation()
        scanLock.lock()
        defer { scanLock.unlock() }
        try Task.checkCancellation()
        guard try RecordingTime.backfillComplete(in: source.root) else { throw CoreError.storageFailure }
        reporting?(.readingLedger(entries: 0))
        let directory = try workingDirectory()
        let cacheDirectory = directory.appending(path: "page-index", directoryHint: .isDirectory)
        guard try resolvedDestination(cacheDirectory).path == cacheDirectory.path else { throw AudioError.unsafeLocation }
        let legacyURL = directory.appending(path: "index.json")
        // A large monolithic derived cache costs more to decode than to rebuild.
        // The original pages and the current per-batch checkpoints are unaffected.
        let legacy = readCache(at: legacyURL, maximumSize: 4 * 1024 * 1024)
        var entries: [LedgerEntry] = []
        try source.forEachEntry {
            try Task.checkCancellation()
            guard $0.verified else { return }
            entries.append($0)
            if entries.count.isMultiple(of: 256) { reporting?(.readingLedger(entries: entries.count)) }
        }
        entries.sort { lhs, rhs in
            if lhs.scope.device != rhs.scope.device { return lhs.scope.device < rhs.scope.device }
            if lhs.scope.session != rhs.scope.session { return lhs.scope.session < rhs.scope.session }
            if lhs.scope.epoch != rhs.scope.epoch { return lhs.scope.epoch < rhs.scope.epoch }
            return lhs.index < rhs.index
        }

        reporting?(.checkingPages(checked: 0, total: entries.count))
        let hasOffloadDir = FileManager.default.fileExists(atPath: pages.root.appending(path: "offload-index/raw").path)
        let legacyPages = legacy?.pages
        var batchRanges: [(start: Int, end: Int, batch: CacheBatch)] = []
        var cursorStart = entries.startIndex
        while cursorStart < entries.endIndex {
            let batch = CacheBatch(entries[cursorStart])
            let cursorEnd = entries[cursorStart...].firstIndex { !batch.contains($0) } ?? entries.endIndex
            batchRanges.append((cursorStart, cursorEnd, batch))
            cursorStart = cursorEnd
        }

        var grouping = RecordingGroups(root: pages.root, maximumGap: maximumGap)
        if entries.count < 512 || batchRanges.count <= 1 {
            let dirCursor = pages.makeCursor()
            for range in batchRanges {
                let cacheURL = cacheDirectory.appending(path: range.batch.filename)
                let saved = readCache(at: cacheURL)?.pages ?? [:]
                let previous = saved.isEmpty ? readCache(at: cacheDirectory.appending(path: range.batch.previousFilename))?.pages : nil
                var verified: [String: CachedPage] = [:]
                for offset in range.start..<range.end {
                    try Task.checkCancellation()
                    let entry = entries[offset]
                    let (outcome, inCloud, cached) = evaluatePage(entry, saved: saved, legacyPages: previous ?? legacyPages,
                                                                  cursor: dirCursor, hasOffloadDir: hasOffloadDir)
                    if let cached { verified[entry.rawPath] = cached }
                    grouping.add(entry, result: outcome, inCloud: inCloud, layout: cached?.packetlessLayout)
                    if offset == 0 || (offset + 1).isMultiple(of: 64) || offset + 1 == entries.count {
                        report(offset + 1)
                    }
                }
                let changes = verified.filter { saved[$0.key] != $0.value }
                try saveCheckpoint(changes, at: cacheURL)
            }
        } else {
            // Process multi-batch waves across available cores with coarse work chunks so each worker
            // reuses one DirectoryCursor across many batches (fewer barrier syncs and directory opens)
            // while keeping checkpoints deterministic and cancellation responsive between waves.
            let workerCount = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount))
            let batchesPerWave = workerCount * 4
            var waveStart = 0
            var completed = 0
            let allEntries = entries
            while waveStart < batchRanges.count {
                try Task.checkCancellation()
                let waveEnd = min(waveStart + batchesPerWave, batchRanges.count)
                let waveSlice = Array(batchRanges[waveStart..<waveEnd])
                let results = WaveResults(count: waveSlice.count)
                let cancelFlag = AtomicFlag()
                let activeWorkers = min(workerCount, waveSlice.count)
                let stride = (waveSlice.count + activeWorkers - 1) / activeWorkers
                DispatchQueue.concurrentPerform(iterations: activeWorkers) { worker in
                    let dirCursor = self.pages.makeCursor()
                    let dates = RecordingTime.ReceiptReader(in: self.pages.root)
                    let slotStart = worker * stride
                    let slotEnd = min(waveSlice.count, slotStart + stride)
                    guard slotStart < slotEnd else { return }
                    for slot in slotStart..<slotEnd {
                        if worker == 0 && Task.isCancelled { cancelFlag.set() }
                        if cancelFlag.isSet { return }
                        let range = waveSlice[slot]
                        do {
                            // GCD workers and the caller can live for the full scan. Release
                            // Foundation's temporary file objects after each 128-page batch.
                            try autoreleasepool {
                                let cacheURL = cacheDirectory.appending(path: range.batch.filename)
                                let saved = self.readCache(at: cacheURL)?.pages ?? [:]
                                let previous = saved.isEmpty ? self.readCache(
                                    at: cacheDirectory.appending(path: range.batch.previousFilename))?.pages : nil
                                var changes: [String: CachedPage] = [:]
                                var outcomes: [ScannedPage] = []
                                outcomes.reserveCapacity(range.end - range.start)
                                for offset in range.start..<range.end {
                                    if worker == 0 && (offset - range.start) & 31 == 0 && Task.isCancelled { cancelFlag.set() }
                                    if cancelFlag.isSet { return }
                                    let entry = allEntries[offset]
                                    let (outcome, inCloud, cached) = self.evaluatePage(
                                        entry, saved: saved, legacyPages: previous ?? legacyPages,
                                        cursor: dirCursor, hasOffloadDir: hasOffloadDir
                                    )
                                    if let cached, saved[entry.rawPath] != cached { changes[entry.rawPath] = cached }
                                    let date = RecordingGroups.trustedDate(entry, result: outcome, dates: dates)
                                    outcomes.append((outcome, inCloud, cached?.packetlessLayout, date))
                                }
                                if cancelFlag.isSet { return }
                                try self.saveCheckpoint(changes, at: cacheURL)
                                results.store(slot, outcomes: outcomes)
                            }
                        } catch {
                            results.storeError(slot, error: error)
                            cancelFlag.set()
                            return
                        }
                    }
                }
                try Task.checkCancellation()
                if let error = results.firstError { throw error }
                for slot in 0..<waveSlice.count {
                    guard let outcomes = results.outcomes(at: slot) else { throw CancellationError() }
                    let range = waveSlice[slot]
                    autoreleasepool {
                        for (i, offset) in (range.start..<range.end).enumerated() {
                            let (outcome, inCloud, layout, date) = outcomes[i]
                            grouping.add(allEntries[offset], result: outcome, inCloud: inCloud, layout: layout, pageDate: date)
                        }
                    }
                    completed += range.end - range.start
                }
                report(completed)
                waveStart = waveEnd
            }
        }
        try Task.checkCancellation()
        var snapshot = grouping.finish()
        snapshot.samePages = try SamePages.find(in: entries)
        if !snapshot.samePages.isEmpty {
            try snapshot.markDuplicates(order: bluetoothIDs.order(entries, root: source.root))
        }
        // The previous keys combined sessions and could grow without bound.
        // Retire old derived files only after a complete scan, even if too big to decode.
        try Task.checkCancellation()
        removeDerivedFile(legacyURL)
        for range in batchRanges {
            removeDerivedFile(cacheDirectory.appending(path: range.batch.previousFilename))
        }
        return snapshot

        func removeDerivedFile(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return }
            _ = unlink(url.path)
        }

        func report(_ count: Int) {
            reporting?(.checkingPages(checked: count, total: entries.count))
            progress?(count)
        }
    }

    private func evaluatePage(_ entry: LedgerEntry, saved: [String: CachedPage], legacyPages: [String: CachedPage]?,
                              cursor: ArchivePages.DirectoryCursor,
                              hasOffloadDir: Bool) -> (PageOutcome, Bool, CachedPage?) {
        let candidate = saved[entry.rawPath] ?? legacyPages?[entry.rawPath]
        // Recheck only old entries that lack the page evidence needed below.
        if let candidate, candidate.sha256 == entry.sha256, candidate.hasCurrentEvidence {
            do {
                if try cursor.matchesCacheStamp(entry, expectedStamp: candidate.stamp) {
                    return (candidate.outcome(for: entry), false, candidate)
                }
            } catch ArchivePages.ReadFailure.unreadablePage {
                if hasOffloadDir, let remote = try? source.archive.offloadedPage(entry) {
                    return (remote.audioOutcome, true, nil)
                }
                return (.issue(.unreadablePage), false, nil)
            } catch {
                return (.issue(.unreadablePage), false, nil)
            }
        }
        do {
            let (stamp, page) = try cursor.readVerifiedPage(entry)
            let result = CachedPage(sha256: entry.sha256, stamp: stamp, page: page)
            return (result.outcome(for: entry), false, result)
        } catch ArchivePages.ReadFailure.unreadablePage {
            if hasOffloadDir, let remote = try? source.archive.offloadedPage(entry) {
                return (remote.audioOutcome, true, nil)
            }
            return (.issue(.unreadablePage), false, nil)
        } catch let failure as ArchivePages.ReadFailure {
            return (.issue(failure.reason), false, nil)
        } catch {
            return (.issue(.unreadablePage), false, nil)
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

    // Each sorted scan consumes a checkpoint once. Retaining all decoded
    // dictionaries here kept an extra copy of the whole archive between scans.
    private func readCache(at url: URL, maximumSize: Int = 4 * 1024 * 1024) -> Cache? {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (try? ArchivePages.FileStamp(stat: info, maximumSize: maximumSize)) != nil,
              let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(Cache.self, from: data), cache.version == Cache.current,
              cache.interpretation == FlashPage.interpretationRevision else { return nil }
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
private struct CacheBatch: Sendable {
    private static let size: UInt32 = 128
    private let scope: PageScope
    private let number: UInt32

    init(_ entry: LedgerEntry) {
        scope = entry.scope
        number = entry.index / Self.size
    }

    func contains(_ entry: LedgerEntry) -> Bool {
        entry.scope == scope && entry.index / Self.size == number
    }

    var previousFilename: String {
        let key = "\(scope.device):\(scope.epoch):\(number)"
        return hexDigest(Data(key.utf8)) + ".json"
    }

    var filename: String {
        let key = "\(scope.device):\(scope.session):\(scope.epoch):\(number)"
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
        // Offload receipts do not distinguish the two causes. Don't fetch a private original
        // or infer an encryption marker just to show an issue.
        if classification == .suspectedEncrypted { return .issue(.unavailableAudio) }
        guard classification == .audio || classification == .unverified, packetCount > 0 else { return .skipped }
        guard packetTOCs.allSatisfy({ PendantOpus.supports(Data([$0])) }) else { return .issue(.unsupportedPackets) }
        return .audio(timestamp: timestampMilliseconds, packets: packetCount)
    }
}

/// Each cached page holds what the parser said about it, so a cache is valid only for the parser revision that built it.
/// A cache from another revision (or from before the revision was recorded, version 1) is ignored and the next refresh
/// re-parses every local page once, through the same hash-checked read a cache miss already takes. Offloaded pages are
/// listed from their receipts and are not downloaded. Each completed batch is saved atomically in the derived cache.
private struct Cache: Codable, Sendable {
    static let current = 2

    let version: Int
    /// `FlashPage.interpretationRevision` when the cache was built.
    let interpretation: Int
    var pages: [String: CachedPage]
}

private struct CachedPage: Codable, Equatable, Sendable {
    let sha256: String
    let stamp: ArchivePages.FileStamp
    let classification: PageClassification
    let hasEncryptedAudioRecord: Bool?
    let packetlessLayout: FlashPage.PacketlessLayout?
    let index: UInt32?
    let session: UInt32?
    let timestampMilliseconds: UInt64?
    let packetCount: Int
    let supportedPackets: Bool

    var hasCurrentEvidence: Bool {
        if classification == .suspectedEncrypted && hasEncryptedAudioRecord == nil { return false }
        return packetCount > 0 || classification == .malformed || hasEncryptedAudioRecord == true ||
            packetlessLayout != nil
    }

    init(sha256: String, stamp: ArchivePages.FileStamp, page: FlashPage) {
        self.sha256 = sha256
        self.stamp = stamp
        classification = page.classification
        hasEncryptedAudioRecord = page.classification == .suspectedEncrypted ? page.hasEncryptedAudioRecord : nil
        packetlessLayout = page.packetlessLayout
        index = page.index
        session = page.session
        timestampMilliseconds = page.timestampMilliseconds
        packetCount = page.frames.count
        supportedPackets = page.frames.allSatisfy(PendantOpus.supports)
    }

    func outcome(for entry: LedgerEntry) -> PageOutcome {
        if classification == .malformed { return .issue(.malformedPage) }
        guard index == entry.index, session == entry.scope.session else { return .issue(.identityMismatch) }
        if classification == .suspectedEncrypted {
            return .issue(hasEncryptedAudioRecord == true ? .encryptedPage : .unrecognizedData)
        }
        guard (classification == .audio || classification == .unverified), packetCount > 0 else { return .skipped }
        guard supportedPackets else { return .issue(.unsupportedPackets) }
        guard packetCount <= stamp.size else {
            return .issue(.malformedPage)
        }
        return .audio(timestamp: timestampMilliseconds, packets: packetCount)
    }
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

private typealias ScannedPage = (PageOutcome, Bool, FlashPage.PacketlessLayout?, Date?)

private final class WaveResults: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomeSlots: [[ScannedPage]?]
    private var errorSlots: [Error?]

    init(count: Int) {
        outcomeSlots = Array(repeating: nil, count: count)
        errorSlots = Array(repeating: nil, count: count)
    }

    func store(_ index: Int, outcomes: [ScannedPage]) {
        lock.withLock { outcomeSlots[index] = outcomes }
    }

    func storeError(_ index: Int, error: Error) {
        lock.withLock { errorSlots[index] = error }
    }

    func outcomes(at index: Int) -> [ScannedPage]? {
        lock.withLock { outcomeSlots[index] }
    }

    var firstError: Error? {
        lock.withLock { errorSlots.compactMap { $0 }.first }
    }
}
