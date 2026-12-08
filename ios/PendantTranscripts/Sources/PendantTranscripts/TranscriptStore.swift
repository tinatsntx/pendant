import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The steps at which a save, a summary save or a rebuild writes, in order. Tests inject a failure or
/// take a copy of the library (a crash) just before each.
enum TranscriptWriteStep: String, CaseIterable, Sendable {
    /// The new record, written beside the saved one and synced.
    case pendingRecord
    /// The list of days whose exports are about to change.
    case exportsMarker
    /// The search index and summaries, in one transaction.
    case index
    /// The new record renamed over the saved one.
    case record
    /// One day's Markdown export.
    case exports
    /// A daily summary's JSON.
    case summaryFile
    /// A rebuild's new index, built beside the old one.
    case rebuildIndex
    /// The new index renamed over the old one.
    case rebuildSwap
    /// The projection stamp.
    case stamp
}

/// A saved transcript as read in one step, with its version: a digest of the saved file, which changes
/// whenever the transcript is saved again with any difference. Keeper reads a transcript's text and
/// what it says about its source from one snapshot, and checks the version again before the text leaves
/// (`TranscriptStore.versions`).
public struct TranscriptSnapshot: Sendable, Equatable {
    public let transcript: Transcript
    public let version: String

    public init(transcript: Transcript, version: String) {
        self.transcript = transcript
        self.version = version
    }
}

/// A day's passages and summary with a snapshot of each transcript they were read from, in one step.
public struct TranscriptDaySnapshot: Sendable {
    public let day: TranscriptDay
    public let transcripts: [String: TranscriptSnapshot]
}

/// Why a save was refused, in words for the owner.
public enum TranscriptSaveRefusal: Error, LocalizedError, Equatable, Sendable {
    /// The new transcript covers fewer of the recording's pages than the saved one, and the scan it came
    /// from could not read some of the saved one's pages (or could not say): the fuller one is kept.
    case fullerTranscriptKept
    /// Free space on the store's volume is below what the write needs plus the store's reserve
    /// (`TranscriptStore.freeSpaceReserve`). Refused before anything is read for writing or written.
    case notEnoughSpace

    public var errorDescription: String? {
        switch self {
        case .fullerTranscriptKept: "Some of this recording can't be read right now, so Keeper kept the fuller transcript."
        case .notEnoughSpace: "There isn't enough free space to save this safely, so Keeper left every transcript as it was. Free up some space and try again."
        }
    }
}

/// Use a single store per directory. JSON is authoritative. Markdown and the search index
/// are regenerated if a projection update was interrupted.
///
/// Every write is recoverable when the disk fills or the process dies at any point (round 16 at
/// 4c95201; `main` is not). A save writes its new record beside the saved one first and syncs it, then
/// updates the search index and summaries in one transaction, then renames the record into place; only
/// then are the day exports rewritten, and days whose exports may be behind are listed in
/// `.transcript-exports-stale` and rewritten later. The projection stamp stays. A rebuild builds its new
/// index beside the old one, carries over every recording the old index holds whose record is gone, and
/// replaces the old index only once the new one is complete. So an interrupted write leaves either the
/// old transcript complete, or the new record and index in agreement, and no later read deletes
/// anything only the index held.
public actor TranscriptStore {
    /// Free space every write leaves untouched, on top of what the write itself needs: an early refusal
    /// on a nearly full disk. Writes are recoverable without it; it keeps them from starting where they
    /// would likely fail. 64 MiB is far more than the stamp, a day's Markdown, a summary, SQLite's
    /// journal and the queue's status file need, and small beside any iPhone's storage; each write adds
    /// its own size on top (`requireFreeSpace`).
    public static let freeSpaceReserve: Int64 = 64 << 20

    private let root: URL
    private var reserve = TranscriptStore.freeSpaceReserve
    private var availableSpace: @Sendable (URL) -> Int64? = TranscriptStore.availableCapacity
    /// The most a refused write needed, until free space reaches it again (`hasRoomToWrite`).
    private var refusedNeed: Int64?
    private var writeHook: (@Sendable (TranscriptWriteStep) throws -> Void)?
    /// Whether records left beside their saved ones by an interrupted save have been settled since the
    /// store opened (`settlePendingRecords`).
    private var pendingSettled = false
    /// Whether exports listed as stale have been rewritten since the last write left any.
    private var staleExportsTried = false
    private let exportsMarker: URL
    /// Recordings whose saved record the queue last found damaged. Held in memory, never written, so the
    /// queue's status file stays the size `main` writes; the queue finds them again on its next refresh
    /// or run after a launch.
    private var damagedRecordIDs: [String]?
    private let records: URL
    private let markdown: URL
    private let summaries: URL
    private let database: URL
    private let projectionStamp: URL
    private let stampContents: Data
    private let queueStatusFile: URL
    private let dayFormat: DateFormatter
    private let timeFormat: DateFormatter
    /// The zone days and times are named in, fixed for the life of the store.
    public let timeZone: TimeZone
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
    /// Called synchronously at every write that changes what a transcript or a day's note says (a
    /// transcript's JSON, a daily summary), before the write and after it, before any projection work.
    /// Keeper advances its privacy epoch here, so text read before a save is refused at the last check
    /// before it leaves.
    private let privacyChanged: @Sendable () -> Void
    public init(directory: URL, timeZone: TimeZone = .current, privacyChanged: @escaping @Sendable () -> Void = {}) throws {
        guard directory.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        root = directory
        records = directory.appending(path: "recordings", directoryHint: .isDirectory)
        markdown = directory.appending(path: "transcripts", directoryHint: .isDirectory)
        summaries = directory.appending(path: "summaries", directoryHint: .isDirectory)
        database = directory.appending(path: "transcript-search.sqlite3")
        projectionStamp = directory.appending(path: ".transcript-projections")
        exportsMarker = directory.appending(path: ".transcript-exports-stale")
        stampContents = Data(("3 " + timeZone.identifier).utf8)
        queueStatusFile = directory.appending(path: "auto-transcription.json")
        dayFormat = Self.formatter("yyyy-MM-dd", timeZone: timeZone)
        timeFormat = Self.formatter("HH:mm:ss", timeZone: timeZone)
        self.timeZone = timeZone
        self.privacyChanged = privacyChanged
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: markdown, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: summaries, withIntermediateDirectories: true)
    }

    /// Replace the transcript for this recording ID and refresh the affected days and index.
    /// Once JSON is written, a projection error can be retried without duplicating the transcript.
    public func save(_ transcript: Transcript) throws {
        try save(transcript, wallClockAt: nil)
    }

    /// A `yyyy-MM-dd` day from its first instant to the next day's first instant, in a zone. On a day
    /// whose midnight a clock change skips, it starts at the first instant that exists.
    static func interval(of day: String, in zone: TimeZone) -> DateInterval? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let start = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return nil }
        let read = calendar.dateComponents([.year, .month, .day], from: start)
        guard read.year == parts[0], read.month == parts[1], read.day == parts[2] else { return nil }
        return calendar.dateInterval(of: .day, for: start)
    }

    /// Resolve audio offsets through the recording's timeline and persist the resulting dates
    /// in JSON, so later saves, rebuilds and time-zone changes can regenerate daily exports.
    /// The saved JSON holds exactly `main`'s fields, so a save writes the same bytes `main` writes.
    @discardableResult
    public func save(_ input: Transcript, sourceRevision: RecordingRevision? = nil,
                     wallClockAt: (@Sendable (TimeInterval) -> Date)?,
                     unreadablePages: [ClosedRange<UInt32>]? = nil) throws -> Transcript {
        try commit(input, sourceRevision: sourceRevision, wallClockAt: wallClockAt, unreadablePages: unreadablePages)
    }

    /// `save`, writing what `main`'s `save` writes, with refusals before anything is written: a
    /// malformed transcript (`Transcript.isWellFormed`, a superset of `main`'s check), too little free
    /// space (`requireFreeSpace`: eight times the record plus the search database, beyond the reserve),
    /// and a transcript from an incomplete read of fewer pages than the saved one
    /// (`refuseIncompleteRead`). Then, so that running out of space or dying at any point loses nothing:
    /// 1. the new record is written beside the saved one and synced (`pendingRecord`);
    /// 2. the days whose exports change are listed as stale (`exportsMarker`);
    /// 3. the search index and those days' summaries change in one transaction (`index`). A record a
    ///    day lists that cannot be read refuses the save here. Any failure up to this point rolls back
    ///    and removes the new record: the saved record, index and stamp are as they were;
    /// 4. the new record is renamed over the saved one and the folder synced (`record`). The record and
    ///    the index now agree. If the rename itself fails, the next read settles it (`settlePendingRecords`);
    /// 5. the day exports are rewritten (`exports`). A failure here leaves those days listed, and the
    ///    next read rewrites them; the save has still saved.
    /// The projection stamp is never dropped, so no read after an interrupted save rebuilds.
    private func commit(_ input: Transcript, sourceRevision: RecordingRevision?,
                        wallClockAt: (@Sendable (TimeInterval) -> Date)?,
                        unreadablePages: [ClosedRange<UInt32>]?) throws -> Transcript {
        try Task.checkCancellation()
        guard input.isWellFormed else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        var transcript = try wallClockAt.map { try input.mappingWallClock($0) } ?? input
        if let sourceRevision { transcript.sourceRevision = sourceRevision }
        let data = try JSONEncoder().encode(transcript)
        try requireFreeSpace(for: 8 * Int64(data.count) + databaseBytes())
        let target = file(for: transcript.recordingID)
        try refuseIncompleteRead(at: target, of: transcript.recordingID, by: transcript.sourceRevision,
                                 unreadablePages: unreadablePages)
        try ensureProjections()
        // Look again: a rebuild or a settled pending record in `ensureProjections` can have used the
        // space the first look found.
        try requireFreeSpace(for: 8 * Int64(data.count) + databaseBytes())
        let index = try TranscriptIndex(url: database)
        let oldDays = try index.days(for: transcript.recordingID)
        let newDays = days(in: transcript)
        let affected = oldDays.union(newDays)
        try Task.checkCancellation()

        let pending = pendingFile(for: target)
        do {
            try step(.pendingRecord)
            try writeDurably(data, to: pending)
        } catch {
            try? removeIfExists(pending)
            throw error
        }
        let markerExisted = FileManager.default.fileExists(atPath: exportsMarker.path)
        do {
            try step(.exportsMarker)
            try markStale(affected)
        } catch {
            try? removeIfExists(pending)
            throw error
        }
        // Around the authoritative writes: the index makes the new words searchable, and the record
        // holds them.
        privacyChanged()
        defer { privacyChanged() }
        var exports: [TranscriptDay] = []
        do {
            try step(.index)
            try index.beginUpdates()
            try index.update(transcript, days: newDays)
            for day in affected.sorted() {
                let current = try read(day, using: index, keepingSnapshots: false, replacing: transcript).day
                try index.replaceSummary(current.summary, for: day)
                exports.append(current)
            }
            try index.commitUpdates()
        } catch {
            index.rollbackUpdates()
            try? removeIfExists(pending)
            if !markerExisted { try? removeIfExists(exportsMarker) }
            throw error
        }
        do {
            try step(.record)
            try replace(target, with: pending)
        } catch {
            // The index already holds the new words: the next read finishes the rename.
            pendingSettled = false
            throw error
        }
        refusedNeed = nil
        staleExportsTried = false
        writeExports(exports)
        notifyObservers()
        return transcript
    }

    /// Rewrites each day's export as read, and takes the days written off the stale list. Best effort:
    /// a day that fails stays listed for the next read (`rewriteStaleExports`).
    private func writeExports(_ exports: [TranscriptDay]) {
        var written: Set<String> = []
        for day in exports {
            do {
                try step(.exports)
                try writeExport(day)
                written.insert(day.day)
            } catch {
                break
            }
        }
        clearStale(written)
    }

    /// The shared commit rule for every save, manual and automatic: a transcript is never replaced by
    /// one made from fewer of the recording's pages while the scan the new one came from could not read
    /// some of the saved one's pages, or cannot say (`unreadablePages` nil): throws
    /// `TranscriptSaveRefusal.fullerTranscriptKept`. It only reads. A confirmed regrouping (the scan read
    /// every page the saved transcript covered, and the recording is now shorter) replaces it exactly as
    /// `main` would. Without a revision there is nothing to compare, and the saved file is not read, as
    /// on `main`; nothing saved, or a saved file that does not decode, is replaced as on `main` too.
    /// With a revision, a saved file that is there but cannot be read refuses the save with that error:
    /// it may hold the fuller transcript. A saved file that names another recording says nothing about
    /// this one's pages, so it never refuses; the save replaces it, as on `main`.
    private func refuseIncompleteRead(at target: URL, of recordingID: String, by revision: RecordingRevision?,
                                      unreadablePages: [ClosedRange<UInt32>]?) throws {
        guard let revision else { return }
        let data: Data
        do {
            data = try Data(contentsOf: target)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        }
        guard let current = try? decodeTranscript(data), current.recordingID == recordingID,
              let old = current.sourceRevision, revision.coversFewerPages(than: old) else { return }
        if revision.isIncompleteRead(of: old, unreadablePages: unreadablePages) { throw TranscriptSaveRefusal.fullerTranscriptKept }
    }

    public func transcript(for recordingID: String) throws -> Transcript? {
        do {
            return try decodeTranscript(Data(contentsOf: file(for: recordingID)))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// The saved transcript and its version, read together. Nil when none is saved. Throws for a file
    /// that cannot be read or decoded, as `main`'s `transcript(for:)` does.
    public func snapshot(for recordingID: String) throws -> TranscriptSnapshot? {
        do {
            return try decodeSnapshot(file(for: recordingID))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// The current version of each saved transcript among `recordingIDs`, read in one actor call. A
    /// recording with no saved transcript, or one that cannot be read, is left out, so it never matches
    /// a version read earlier.
    public func versions(of recordingIDs: Set<String>) -> [String: String] {
        var result: [String: String] = [:]
        for id in recordingIDs {
            guard let data = try? Data(contentsOf: file(for: id)) else { continue }
            result[id] = Self.version(of: data)
        }
        return result
    }

    /// A day as `transcriptDay` reads it, with the snapshot of each transcript its passages came from,
    /// in one actor call.
    public func daySnapshot(_ day: String) throws -> TranscriptDaySnapshot {
        guard day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        try ensureProjections()
        return try read(day, using: TranscriptIndex(url: database), keepingSnapshots: true)
    }

    func indexedRevisions() throws -> [String: RecordingRevision] {
        try ensureProjections()
        return try TranscriptIndex(url: database).revisions()
    }

    /// How an automatic save ended.
    enum AutomaticSave: Equatable, Sendable {
        /// This recording's transcript of this revision is saved, now or already.
        case saved
        /// Not saved: the transcript from an incomplete read was refused, and the fuller one is kept.
        case kept
        /// Not saved: another save of a different revision landed first. `main` returns false here.
        case raced
        /// Not saved: the saved record is damaged. `main` throws here; nothing is written either way.
        case damaged
    }

    /// A manual transcription can complete while the queue is exporting or recognizing.
    /// Compare and save in one actor turn so the older operation cannot overwrite it. Never replaces a
    /// transcript made from more of the recording's pages (`RecordingRevision.coversFewerPages`). A
    /// damaged saved record is reported as damaged, not missing, and nothing is written, where `main`
    /// throws; every other error is `main`'s.
    func saveAutomatically(_ input: Transcript, recording: TranscriptionRecording,
                           replacing previous: Transcript?) throws -> AutomaticSave {
        let current: Transcript?
        switch try savedRecord(for: recording.id) {
        case .damaged: return .damaged
        case .missing: current = nil
        case .readable(let transcript): current = transcript
        }
        guard current == previous else { return current?.sourceRevision == recording.source ? .saved : .raced }
        do {
            _ = try commit(input, sourceRevision: recording.source, wallClockAt: recording.wallClockAt,
                           unreadablePages: recording.unreadablePages)
        } catch TranscriptSaveRefusal.fullerTranscriptKept {
            return .kept
        }
        return .saved
    }

    /// A saved record as read for a commit decision.
    enum SavedRecord: Equatable, Sendable {
        case missing
        /// It does not decode.
        case damaged
        case readable(Transcript)
    }

    /// The saved record, telling a missing record from a damaged one. Storage and protection errors
    /// still throw.
    func savedRecord(for recordingID: String) throws -> SavedRecord {
        do {
            guard let transcript = try transcript(for: recordingID) else { return .missing }
            return .readable(transcript)
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {
            return .damaged
        }
    }

    /// Which of `recordingIDs` have a saved record that does not decode now, even if an index built
    /// before it was damaged still lists it. Each recording is checked on its own: any other read error,
    /// such as file protection, is not damage and never stops the others; the queue meets it again when
    /// it reads that record for its commit and counts a failed attempt, as on `main`. A recording with
    /// no saved record is not damaged.
    func damagedRecords(among recordingIDs: [String]) throws -> Set<String> {
        var damaged: Set<String> = []
        for id in recordingIDs {
            try Task.checkCancellation()
            do {
                _ = try transcript(for: id)
            } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                damaged.insert(id)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        return damaged
    }

    /// The queue's status as `main` saves it, with the damaged records found since launch
    /// (`damagedRecordIDs`, held in memory only). `queuedCount` is what Keeper will transcribe: the
    /// saved count, which counts as `main` does, less the recordings Keeper skips (`uncountedRecordings`).
    public func autoTranscriptionStatus() throws -> AutoTranscriptionStatus {
        var status = try savedStatus()
        status.queuedCount = max(0, status.queuedCount - uncountedRecordings)
        status.damagedRecordIDs = damagedRecordIDs
        status.uncountedRecordings = uncountedRecordings
        return status
    }

    /// The status file as saved.
    private func savedStatus() throws -> AutoTranscriptionStatus {
        do {
            return try JSONDecoder().decode(AutoTranscriptionStatus.self, from: Data(contentsOf: queueStatusFile))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AutoTranscriptionStatus()
        }
    }

    /// Writes `main`'s fields, with the count as `main` counts; the damage list and the recordings Keeper
    /// skips stay in memory.
    func saveStatus(_ status: AutoTranscriptionStatus) throws {
        damagedRecordIDs = status.damagedRecordIDs
        uncountedRecordings = status.uncountedRecordings
        var saved = status
        saved.queuedCount += status.uncountedRecordings
        try JSONEncoder().encode(saved).write(to: queueStatusFile, options: .atomic)
        notifyObservers()
    }

    /// Recordings `main` would count as queued that Keeper skips (damaged records, and recordings an
    /// incomplete read would shorten). Held in memory, so the saved count is `main`'s.
    private var uncountedRecordings = 0

    /// Yields immediately and after each committed change, coalescing slow consumers.
    public func updates() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in Task { await self?.stopObserving(id) } }
        observers[id] = continuation
        continuation.yield(())
        return stream
    }

    private func stopObserving(_ id: UUID) { observers.removeValue(forKey: id) }
    private func notifyObservers() { for observer in observers.values { observer.yield(()) } }

    /// As on `main`, the status file is written only when `main`'s count changes: `count` is what
    /// Keeper will transcribe and `uncounted` the recordings `main` would count too. A change in what
    /// Keeper shows only (the damaged records, or the recordings it skips) updates memory and tells
    /// observers.
    func updateQueuedCount(_ count: Int, uncounted: Int, damagedRecordIDs damaged: [String]?) throws {
        var status = try savedStatus()
        if status.queuedCount != count + uncounted {
            status.queuedCount = count
            status.uncountedRecordings = uncounted
            status.damagedRecordIDs = damaged
            try saveStatus(status)
        } else if damagedRecordIDs != damaged || uncountedRecordings != uncounted {
            damagedRecordIDs = damaged
            uncountedRecordings = uncounted
            notifyObservers()
        }
    }

    /// Whether free space is above the reserve and the search database's size, the least any write
    /// needs, and above what the last refused write needed (`requireFreeSpace`). Below it a write would
    /// be refused, so the queue asks for no charging wake and starts no run until space is freed.
    public func hasRoomToWrite() -> Bool {
        guard (try? requireFreeSpace(for: databaseBytes(), remembering: false)) != nil else { return false }
        if let refusedNeed {
            guard let free = availableSpace(root), free >= refusedNeed else { return false }
            self.refusedNeed = nil
        }
        return true
    }

    /// Sets the reserve, and optionally how free space is read. Tests only.
    func useFreeSpace(reserve: Int64, available: (@Sendable (URL) -> Int64?)? = nil) {
        self.reserve = reserve
        if let available { availableSpace = available }
    }

    /// Calls `hook` just before each write step; what it throws fails that step. Tests only.
    func useWriteHook(_ hook: (@Sendable (TranscriptWriteStep) throws -> Void)?) {
        writeHook = hook
    }

    private func step(_ step: TranscriptWriteStep) throws {
        try writeHook?(step)
    }

    /// Refuses with `TranscriptSaveRefusal.notEnoughSpace`, before anything is written, unless the
    /// store's volume has `bytes` free beyond the reserve. Free space that cannot be read refuses too. A
    /// refusal is remembered until that much is free (`hasRoomToWrite`).
    private func requireFreeSpace(for bytes: Int64, remembering: Bool = true) throws {
        let (needed, overflow) = reserve.addingReportingOverflow(max(0, bytes))
        guard !overflow, let free = availableSpace(root), free >= needed else {
            if remembering { refusedNeed = max(refusedNeed ?? 0, overflow ? .max : needed) }
            throw TranscriptSaveRefusal.notEnoughSpace
        }
    }

    /// Free space on `url`'s volume: on Apple platforms what the system can make available for an
    /// important write (`volumeAvailableCapacityForImportantUsage`), else the volume's available
    /// capacity; elsewhere the file system's free size (`statvfs`).
    static func availableCapacity(_ url: URL) -> Int64? {
        #if canImport(Darwin)
        // A fresh URL: `URL` caches resource values, so the same instance would keep reporting the
        // space from its first look.
        let url = URL(fileURLWithPath: url.path)
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
            if let capacity = values.volumeAvailableCapacity { return Int64(capacity) }
        }
        #endif
        return ((try? FileManager.default.attributesOfFileSystem(forPath: url.path))?[.systemFreeSize] as? NSNumber)?.int64Value
    }

    /// The bytes of the regular files directly in `directory`, or of one file.
    private func bytes(in url: URL) -> Int64 {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: url.path) else {
            return ((try? manager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        }
        return names.reduce(0) { total, name in
            total + (((try? manager.attributesOfItem(atPath: url.appending(path: name).path))?[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }

    /// The search database with its journal, the headroom SQLite may need to rewrite it.
    private func databaseBytes() -> Int64 {
        ["", "-journal", "-wal", "-shm"].reduce(0) { total, suffix in
            total + bytes(in: database.deletingLastPathComponent().appending(path: database.lastPathComponent + suffix))
        }
    }

    /// Searches consecutive words as a literal phrase, case- and diacritic-insensitively.
    public func search(_ phrase: String, limit: Int = 50) throws -> [TranscriptSearchHit] {
        let query = phrase.replacingOccurrences(of: "\0", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, limit > 0 else { return [] }
        try Task.checkCancellation()
        try ensureProjections()
        return try TranscriptIndex(url: database).search(query, limit: limit)
    }

    /// Searches like `search` and reads each match's segments from the saved transcript in the same
    /// actor call, so a transcript saved meanwhile cannot pair old match offsets with new text. A match
    /// whose transcript is gone, or whose offsets no longer start a segment, is left out. A transcript
    /// that cannot be read throws, as a day read does.
    public func searchMatches(_ phrase: String, limit: Int = 50) throws -> [TranscriptSearchMatch] {
        let hits = try search(phrase, limit: limit)
        var transcripts: [String: TranscriptSnapshot?] = [:]
        var matches: [TranscriptSearchMatch] = []
        for hit in hits {
            try Task.checkCancellation()
            if transcripts[hit.recordingID] == nil {
                transcripts[hit.recordingID] = .some(try snapshot(for: hit.recordingID))
            }
            guard let snapshot = transcripts[hit.recordingID] ?? nil else { continue }
            let segments = snapshot.transcript.segments(for: hit)
            guard !segments.isEmpty else { continue }
            matches.append(TranscriptSearchMatch(recordingID: hit.recordingID, transcript: snapshot.transcript,
                                                 segments: segments, version: snapshot.version))
        }
        return matches
    }

    public func searchSummaries(_ phrase: String, limit: Int = 50) throws -> [DailySummaryMatch] {
        let query = phrase.replacingOccurrences(of: "\0", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard limit > 0, query.contains(where: { $0.isLetter || $0.isNumber }) else { return [] }
        try ensureProjections()
        return try TranscriptIndex(url: database).searchSummaries(query, limit: limit)
    }

    public func daysWithSummaries() throws -> [String] {
        try ensureProjections()
        return try TranscriptIndex(url: database).days(summarized: true)
    }

    public func daysNeedingSummary() throws -> [String] {
        try ensureProjections()
        return try TranscriptIndex(url: database).days(summarized: false)
    }

    public func transcriptDay(_ day: String) throws -> TranscriptDay {
        guard day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        try ensureProjections()
        return try snapshot(day, using: TranscriptIndex(url: database))
    }

    /// A recording can grow while the model is generating. Commit only against the same passages. The
    /// summary's space is checked before anything is read, so a refusal never follows a rebuild's
    /// writes. The day is listed as stale, the summary JSON (authoritative) is written atomically, then
    /// the index and the export are updated; if they fail, the day stays listed and the next read
    /// updates them. The projection stamp is never dropped.
    @discardableResult
    func saveSummary(_ summary: DailySummary, for original: TranscriptDay) throws -> Bool {
        let data = try JSONEncoder().encode(SavedDailySummary(fingerprint: original.fingerprint, summary: summary))
        try requireFreeSpace(for: 8 * Int64(data.count) + databaseBytes())
        let current = try transcriptDay(original.day)
        guard current.fingerprint == original.fingerprint, !current.passages.isEmpty else { return false }
        try Task.checkCancellation()
        let markerExisted = FileManager.default.fileExists(atPath: exportsMarker.path)
        try step(.exportsMarker)
        try markStale([current.day])
        privacyChanged()
        defer { privacyChanged() }
        do {
            try step(.summaryFile)
            try data.write(to: summaryFile(current.day), options: .atomic)
        } catch {
            if !markerExisted { try? removeIfExists(exportsMarker) }
            throw error
        }
        refusedNeed = nil
        staleExportsTried = false
        if (try? rewriteExports(for: current.day)) != nil { clearStale([current.day]) }
        notifyObservers()
        return true
    }

    /// Recreate the SQLite database and the daily Markdown projections from the saved JSON, without
    /// losing anything only the old index holds. It does not start unless twice the saved records, the
    /// exports and the database fit in free space beyond the reserve. Records an interrupted save left
    /// beside their saved ones are settled first (`settlePendingRecords`). The new index is built beside
    /// the old one; every recording the old index holds whose record is gone is carried over with its
    /// days and their summaries, and those days' exports are left as they are. A record that cannot be
    /// read stops the rebuild, as on `main`, but the old index, the stamp and every file stay exactly as
    /// they were. Only a complete new index replaces the old one, by an atomic rename after the stamp is
    /// dropped; then the exports are rewritten and the stamp written. An interruption after the rename
    /// leaves the stamp absent, and the next read rebuilds again, losing nothing.
    public func rebuild() throws {
        try Task.checkCancellation()
        try requireFreeSpace(for: 2 * bytes(in: records) + bytes(in: markdown) + databaseBytes())
        try settlePendingRecords(indexing: false)
        let building = sibling(of: database, suffix: ".rebuild")
        try removeDatabase(at: building)
        var allDays: Set<String> = []
        var keptDays: Set<String> = []
        var exports: [TranscriptDay] = []
        do {
            try step(.rebuildIndex)
            let index = try TranscriptIndex(url: building)
            try index.createSchema()
            try index.beginUpdates()
            let files = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
            for url in files where url.pathExtension == "json" {
                try Task.checkCancellation()
                let transcript = try decodeTranscript(Data(contentsOf: url))
                let days = days(in: transcript)
                try index.update(transcript, days: days)
                allDays.formUnion(days)
            }
            keptDays = try carryOver(into: index)
            for day in allDays.subtracting(keptDays).sorted() {
                try Task.checkCancellation()
                let current = try read(day, using: index, keepingSnapshots: false).day
                try index.replaceSummary(current.summary, for: day)
                exports.append(current)
            }
            try index.commitUpdates()
        } catch {
            try? removeDatabase(at: building)
            throw error
        }
        syncFile(building)
        if FileManager.default.fileExists(atPath: database.path) {
            // A rollback journal still beside the old index would be applied to the new one.
            guard !FileManager.default.fileExists(atPath: sibling(of: database, suffix: "-journal").path) else {
                try? removeDatabase(at: building)
                throw CocoaError(.fileWriteUnknown)
            }
        } else {
            for suffix in ["-journal", "-wal", "-shm"] { try removeIfExists(sibling(of: database, suffix: suffix)) }
        }
        do {
            try step(.rebuildSwap)
            try invalidateProjections()
            try replace(database, with: building)
        } catch {
            try? removeDatabase(at: building)
            throw error
        }
        var unwritten = Set(exports.map(\.day))
        for day in exports {
            do {
                try step(.exports)
                try writeExport(day)
                unwritten.remove(day.day)
            } catch {
                break
            }
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: markdown, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.lastPathComponent.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}\.md/) != nil {
            let day = url.deletingPathExtension().lastPathComponent
            if !allDays.contains(day), !keptDays.contains(day) { try? removeIfExists(url) }
        }
        try step(.stamp)
        if unwritten.isEmpty { try removeIfExists(exportsMarker) } else { try writeStale(unwritten) }
        try stampContents.write(to: projectionStamp, options: .atomic)
        staleExportsTried = !unwritten.isEmpty
        refusedNeed = nil
        notifyObservers()
    }

    /// Copies into a rebuilt index every recording the old index holds whose record is gone, with its
    /// days and their summaries, and returns those days. An old index that holds nothing readable (not a
    /// database, corrupt, or no tables) gives nothing; one that cannot be read for any other reason,
    /// such as a full disk, stops the rebuild, so nothing is lost.
    private func carryOver(into index: TranscriptIndex) throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: database.path) else { return [] }
        var kept: Set<String> = []
        do {
            let old = try TranscriptIndex(url: database)
            for id in try old.recordingIDs() where !FileManager.default.fileExists(atPath: file(for: id).path) {
                guard let stored = try old.storedRecording(id) else { continue }
                try index.insert(stored, as: id)
                kept.formUnion(stored.days)
            }
            for day in kept.sorted() {
                if let text = try old.summaryText(for: day) { try index.insertSummaryText(text, for: day) }
            }
        } catch let failure as SQLiteFailure where failure.meansNothingReadable {
            return []
        }
        return kept
    }

    /// Rebuilds when the stamp is missing or stale or the index is gone. Otherwise finishes what an
    /// interrupted save left: a new record beside its saved one (`settlePendingRecords`), and exports
    /// listed as stale (`rewriteStaleExports`); neither ever throws for a read.
    private func ensureProjections() throws {
        if (try? Data(contentsOf: projectionStamp)) != stampContents
            || !FileManager.default.fileExists(atPath: database.path) {
            try rebuild()
            return
        }
        if !pendingSettled { try? settlePendingRecords(indexing: true) }
        if !staleExportsTried { rewriteStaleExports() }
    }

    private func invalidateProjections() throws { try removeIfExists(projectionStamp) }

    // MARK: Recoverable writes

    private func pendingFile(for target: URL) -> URL {
        target.deletingLastPathComponent().appending(path: target.lastPathComponent + ".saving")
    }

    private func sibling(of url: URL, suffix: String) -> URL {
        url.deletingLastPathComponent().appending(path: url.lastPathComponent + suffix)
    }

    /// Writes `data` to a new file and syncs it to storage.
    private func writeDurably(_ data: Data, to url: URL) throws {
        try removeIfExists(url)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    /// Renames `source` over `destination` in one step, then syncs the folder.
    private func replace(_ destination: URL, with source: URL) throws {
        guard rename(source.path, destination.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)])
        }
        syncFile(destination.deletingLastPathComponent())
    }

    private func syncFile(_ url: URL) {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return }
        _ = fsync(descriptor)
        close(descriptor)
    }

    private func removeDatabase(at url: URL) throws {
        try removeIfExists(url)
        for suffix in ["-journal", "-wal", "-shm"] { try removeIfExists(sibling(of: url, suffix: suffix)) }
    }

    /// The days listed as stale; nil when the list is there but cannot be read (every day is then).
    private func staleDays() -> Set<String>? {
        guard let data = try? Data(contentsOf: exportsMarker) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)).map(Set.init)
    }

    private func writeStale(_ days: Set<String>) throws {
        try JSONEncoder().encode(days.sorted()).write(to: exportsMarker, options: .atomic)
    }

    /// Lists `days` as stale, with any already listed.
    private func markStale(_ days: Set<String>) throws {
        guard let listed = staleDays() else { return }
        guard !days.isSubset(of: listed) else { return }
        try writeStale(listed.union(days))
    }

    /// Takes `days` off the stale list. Best effort: a day left listed is only rewritten again.
    private func clearStale(_ days: Set<String>) {
        guard !days.isEmpty, let listed = staleDays() else { return }
        let remaining = listed.subtracting(days)
        if remaining.isEmpty { try? removeIfExists(exportsMarker) } else if remaining != listed { try? writeStale(remaining) }
    }

    /// Rewrites the exports of the days listed as stale, once after each write that left any, and takes
    /// those written off the list. A day that cannot be read now (a damaged record, or one whose record
    /// is gone) stays listed; reads never fail for this.
    private func rewriteStaleExports() {
        staleExportsTried = true
        guard FileManager.default.fileExists(atPath: exportsMarker.path) else { return }
        guard let index = try? TranscriptIndex(url: database) else { return }
        let listed: Set<String>
        if let days = staleDays() {
            listed = days
        } else {
            listed = Set((try? index.days(summarized: true)) ?? []).union((try? index.days(summarized: false)) ?? [])
        }
        var written: Set<String> = []
        for day in listed.sorted() where (try? rewriteExports(for: day, using: index)) != nil {
            written.insert(day)
        }
        if staleDays() == nil, written == listed { try? removeIfExists(exportsMarker) } else { clearStale(written) }
    }

    /// Settles records an interrupted save left beside their saved ones (`*.json.saving`). The new record
    /// was synced before the index changed, so a whole one that names the recording its file is for is
    /// finished: with `indexing`, its days are listed as stale and the index updated in one transaction
    /// before it is renamed into place; without (a rebuild, which indexes every record), it is renamed.
    /// Anything else is removed. A failure leaves it for the next read.
    private func settlePendingRecords(indexing: Bool) throws {
        pendingSettled = true
        let names = (try? FileManager.default.contentsOfDirectory(atPath: records.path)) ?? []
        for name in names where name.hasSuffix(".json.saving") {
            let pending = records.appending(path: name)
            let target = records.appending(path: String(name.dropLast(".saving".count)))
            guard let data = try? Data(contentsOf: pending), let transcript = try? decodeTranscript(data),
                  transcript.isWellFormed, file(for: transcript.recordingID).path == target.path else {
                try removeIfExists(pending)
                continue
            }
            if indexing {
                let index = try TranscriptIndex(url: database)
                let newDays = days(in: transcript)
                try markStale(try index.days(for: transcript.recordingID).union(newDays))
                privacyChanged()
                defer { privacyChanged() }
                do {
                    try index.beginUpdates()
                    try index.update(transcript, days: newDays)
                    try index.commitUpdates()
                } catch {
                    index.rollbackUpdates()
                    pendingSettled = false
                    throw error
                }
                staleExportsTried = false
            }
            try replace(target, with: pending)
        }
    }

    private func removeIfExists(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    private func file(for recordingID: String) -> URL {
        let digest = SHA256.hash(data: Data(recordingID.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return records.appending(path: name + ".json")
    }

    /// Reads a saved transcript.
    private func decodeSnapshot(_ url: URL) throws -> TranscriptSnapshot {
        try decodeSnapshot(Data(contentsOf: url))
    }

    /// A record that cannot be decoded (truncated, a missing field) throws `fileReadCorruptFile` wherever
    /// `main` would throw a decoding error. Reads accept exactly what `main`'s reads accept. Errors
    /// reading the file itself, such as file protection while the iPhone is locked, still throw as they are.
    private func decodeSnapshot(_ data: Data) throws -> TranscriptSnapshot {
        TranscriptSnapshot(transcript: try decodeTranscript(data), version: Self.version(of: data))
    }

    /// The transcript alone, as `main` reads it, without hashing the file.
    private func decodeTranscript(_ data: Data) throws -> Transcript {
        do {
            return try JSONDecoder().decode(Transcript.self, from: data)
        } catch is DecodingError {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    static func version(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func days(in transcript: Transcript) -> Set<String> {
        let dates = transcript.segments.compactMap { segment in
            segment.text.contains(where: { !$0.isWhitespace }) ? transcript.startDate(for: segment) : nil
        }
        return Set(dates.map { dayFormat.string(from: $0) })
    }

    private func summaryFile(_ day: String) -> URL { summaries.appending(path: day + ".json") }

    private func snapshot(_ day: String, using index: TranscriptIndex) throws -> TranscriptDay {
        try read(day, using: index, keepingSnapshots: false).day
    }

    /// A day's passages and summary, from the records the index lists on it. A record that cannot be
    /// read throws, as on `main`. Each transcript's snapshot, with its version, is kept only when asked
    /// for (`daySnapshot`); otherwise each is read as `main` reads it and dropped once its passages are
    /// taken. `replacing` stands in for its recording's record: a save reads its days with the new
    /// transcript before the record is renamed into place.
    private func read(_ day: String, using index: TranscriptIndex, keepingSnapshots: Bool,
                      replacing: Transcript? = nil) throws -> TranscriptDaySnapshot {
        var passages: [DailyPassage] = []
        var snapshots: [String: TranscriptSnapshot] = [:]
        for id in try index.recordings(for: day) {
            try Task.checkCancellation()
            let transcript: Transcript
            if let replacing, replacing.recordingID == id {
                transcript = replacing
            } else {
                let data = try Data(contentsOf: file(for: id))
                transcript = try decodeTranscript(data)
                if keepingSnapshots { snapshots[id] = TranscriptSnapshot(transcript: transcript, version: Self.version(of: data)) }
            }
            for segment in transcript.segments {
                let date = transcript.startDate(for: segment)
                let text = segment.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                if dayFormat.string(from: date) == day, !text.isEmpty {
                    passages.append(DailyPassage(recordingID: id, offset: segment.startOffset, date: date, text: text))
                }
            }
        }
        passages.sort { ($0.date, $0.recordingID, $0.offset, $0.text) < ($1.date, $1.recordingID, $1.offset, $1.text) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digest = SHA256.hash(data: try encoder.encode(passages))
        let fingerprint = Data(digest).base64EncodedString()
        let saved: SavedDailySummary?
        do {
            saved = try JSONDecoder().decode(SavedDailySummary.self, from: Data(contentsOf: summaryFile(day)))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { saved = nil }
        let detail = TranscriptDay(day: day, passages: passages, summary: saved?.fingerprint == fingerprint ? saved?.summary : nil,
                                   fingerprint: fingerprint, shown: Self.interval(of: day, in: timeZone),
                                   timeZoneIdentifier: timeZone.identifier)
        return TranscriptDaySnapshot(day: detail, transcripts: snapshots)
    }

    /// Updates a day's summary in the index, in one transaction, and rewrites its export.
    private func rewriteExports(for day: String, using index: TranscriptIndex? = nil) throws {
        let index = try index ?? TranscriptIndex(url: database)
        let current = try snapshot(day, using: index)
        try step(.index)
        do {
            try index.beginUpdates()
            try index.replaceSummary(current.summary, for: day)
            try index.commitUpdates()
        } catch {
            index.rollbackUpdates()
            throw error
        }
        try step(.exports)
        try writeExport(current)
    }

    /// Writes a day's Markdown export as read, or removes it when the day has no passages, and removes
    /// a summary that no longer matches the day's passages, as `main` does.
    private func writeExport(_ current: TranscriptDay) throws {
        let day = current.day
        let destination = markdown.appending(path: day + ".md")
        if current.summary == nil { try removeIfExists(summaryFile(day)) }
        guard !current.passages.isEmpty else {
            try removeIfExists(destination)
            return
        }
        var document = "# \(day)\n"
        if let summary = current.summary {
            document += "\n## Summary\n\n_\(summary.engine.rawValue)_\n\n\(summary.text)\n\n## Passages\n"
        }
        for paragraph in current.passages {
            document += "\n**\(timeFormat.string(from: paragraph.date))** \(paragraph.text)\n"
        }
        try Data(document.utf8).write(to: destination, options: .atomic)
    }

    private static func formatter(_ pattern: String, timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter
    }
}
