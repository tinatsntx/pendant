import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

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

/// A day with saved, dated words. Counts refer to recordings, not conversations.
public struct TranscriptCalendarDay: Identifiable, Sendable, Equatable {
    public let day: String
    public let recordings: Int
    public var id: String { day }
}

/// Use a single store per directory. JSON is authoritative. Markdown and the search index
/// are regenerated if a projection update was interrupted.
///
/// Every write survives a full disk or a kill at any step (issue #37):
/// - A transcript or summary is replaced by one atomic rename, so its JSON is the old one or the new one.
/// - The search index changes in SQLite transactions, so it is the old index or the new one.
/// - The stamp (`.transcript-projections`) is removed before a write and written back only once every
///   projection is current, so an interrupted write is finished by a rebuild.
/// - A rebuild fills a new index beside the old one and swaps it in with one rename. It keeps the old
///   index's words for any recording whose JSON is missing or no longer decodes (`carried_over`), so
///   words that exist only in the index are never dropped. A record that cannot be read for now (locked,
///   protected, an I/O error) stops the rebuild instead, and it is tried again later.
/// - While a rebuild cannot finish, reads and saves use the index in place, and the stamp stays absent.
/// - Automatic transcription replaces a damaged record only after moving it, unchanged, to
///   `recordings-damaged/`, which nothing else reads.
/// - Ask's passage index (`PassageIndex.swift`) changes in the same transactions as the words, so it
///   needs no write step of its own.
public actor TranscriptStore {
    private let records: URL
    /// Damaged records that automatic transcription replaced, kept unchanged. No rebuild, listing or
    /// export reads them, and the store never removes them.
    private let quarantine: URL
    private let markdown: URL
    private let summaries: URL
    let database: URL
    /// Where a rebuild fills the new index before swapping it in.
    private let staging: URL
    private let projectionStamp: URL
    private let stampContents: Data
    // Undated transcripts stay readable by ID but have no daily projections.
    let hasCalendarDate: @Sendable (Transcript) -> Bool
    private let queueStatusFile: URL
    let dayFormat: DateFormatter
    private let timeFormat: DateFormatter
    /// The zone days and times are named in, fixed for the life of the store.
    public let timeZone: TimeZone
    private struct Observer {
        let stream: AsyncStream<Void>.Continuation
        let includeStatus: Bool
        let day: String?
        let recordingID: String?
    }
    private var observers: [UUID: Observer] = [:]
    /// Called synchronously, in memory only, around each write of a transcript's JSON or a daily
    /// summary's JSON: before the write and when the save returns or throws. Keeper advances its
    /// privacy epoch here, so text read before a save is refused at the last check before it leaves.
    /// It writes nothing, and the save writes exactly what it would write without it.
    private let privacyChanged: @Sendable () -> Void
    /// Called before each step that changes a file, with the step's name. Tests inject a full disk or a
    /// kill here (`StoreFaultTests`). It does nothing in the app.
    private var checkpoint: @Sendable (String) throws -> Void = { _ in }
    /// Free bytes for important writes on the store's volume (counting space the system can purge), or
    /// nil when unknown. Only the room check before a rebuild reads it. Tests replace it.
    private var freeSpace: @Sendable () -> Int64?
    /// Bytes actually free on the store's volume now, or nil when unknown. Every "has space grown?"
    /// comparison uses this one measure (the space wait and the rebuild retry), so a reading is never
    /// compared with one of the other kind. Tests replace it with `freeSpace`.
    private var realFreeSpace: @Sendable () -> Int64?
    /// Set when a rebuild fails, cleared when one succeeds. While it is set and nothing has changed,
    /// reads use the index in place instead of retrying a full rebuild on every call.
    private var deferredRebuild: DeferredRebuild?
    /// The free space when a write last failed because the disk was full, until space grows by
    /// `retryGrowth`, a save or rebuild succeeds, or the store is reopened (`isWaitingForSpace`).
    private var spaceWait: Int64?
    /// Whether a rebuild first checks for room (`requireRoomForRebuild`). Tests turn it off to reach a
    /// real full disk in the middle of a rebuild.
    private var checksRoomBeforeRebuild = true
    /// How many rebuilds this store has started, for tests.
    private(set) var rebuildAttempts = 0
    /// Moves on with every committed change to the index (a save, a summary, a rebuild's swap), so a
    /// caller reading the passage index in several steps can tell whether it changed in between: paging
    /// by offset over a changed index may skip a match (review round 2, G3).
    private(set) var indexGeneration: UInt64 = 0

    private struct DeferredRebuild {
        let at: ContinuousClock.Instant
        let freeSpace: Int64?
    }

    /// Thrown inside a rebuild refused for lack of room before it wrote anything; `rebuild()` reports it
    /// as `fileWriteOutOfSpace`.
    private struct RebuildDoesNotFit: Error {}

    /// A deferred rebuild is tried again after this long, or once free space grows by `retryGrowth`.
    static let retryInterval: Duration = .seconds(120)
    static let retryGrowth: Int64 = 1 << 20
    /// A rebuild needs room for a new index the size of the readable one in place, plus this reserve for
    /// its journal and growth.
    static let rebuildReserve: Int64 = 8 << 20

    public init(directory: URL, timeZone: TimeZone = .current,
                hasCalendarDate: (@Sendable (Transcript) -> Bool)? = nil,
                privacyChanged: @escaping @Sendable () -> Void = {}) throws {
        self.hasCalendarDate = hasCalendarDate ?? { _ in true }
        guard directory.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        records = directory.appending(path: "recordings", directoryHint: .isDirectory)
        quarantine = directory.appending(path: "recordings-damaged", directoryHint: .isDirectory)
        markdown = directory.appending(path: "transcripts", directoryHint: .isDirectory)
        summaries = directory.appending(path: "summaries", directoryHint: .isDirectory)
        database = directory.appending(path: "transcript-search.sqlite3")
        staging = directory.appending(path: "transcript-search.sqlite3.rebuild")
        projectionStamp = directory.appending(path: ".transcript-projections")
        // 4: the index keeps carried-over words. An index written by an earlier version is rebuilt once,
        // keeping every word it holds.
        // 5: the index holds passages for Ask (phase 3a, `PassageIndex.swift`). The same rebuild adds them
        // from the JSON and keeps the words of an index written by 3 or 4, carried-over words included.
        // 8: restore daily projections and passage rows for legacy recordings
        // after the one-time archive backfill has checked every page.
        stampContents = Data(((hasCalendarDate == nil ? "5 " : "8 ") + timeZone.identifier).utf8)
        queueStatusFile = directory.appending(path: "auto-transcription.json")
        dayFormat = Self.formatter("yyyy-MM-dd", timeZone: timeZone)
        timeFormat = Self.formatter("HH:mm:ss", timeZone: timeZone)
        self.timeZone = timeZone
        self.privacyChanged = privacyChanged
        let volume = directory
        freeSpace = { Self.availableSpace(at: volume) }
        realFreeSpace = { Self.realSpace(at: volume) }
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: markdown, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: summaries, withIntermediateDirectories: true)
    }

    func setCheckpoint(_ checkpoint: @escaping @Sendable (String) throws -> Void) {
        self.checkpoint = checkpoint
    }

    /// Tests: both measures report the same value.
    func setFreeSpace(_ freeSpace: @escaping @Sendable () -> Int64?) {
        self.freeSpace = freeSpace
        realFreeSpace = freeSpace
    }

    func setRealFreeSpace(_ realFreeSpace: @escaping @Sendable () -> Int64?) {
        self.realFreeSpace = realFreeSpace
    }

    func setChecksRoomBeforeRebuild(_ checks: Bool) {
        checksRoomBeforeRebuild = checks
    }

    /// Read through a new URL each time: a URL caches resource values, so reusing one would keep
    /// reporting the free space from its first read.
    static func availableSpace(at url: URL) -> Int64? {
        let values = try? URL(fileURLWithPath: url.path, isDirectory: true).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                       .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// The bytes actually free now, not counting purgeable space. Read through a new URL, as above.
    static func realSpace(at url: URL) -> Int64? {
        let values = try? URL(fileURLWithPath: url.path, isDirectory: true).resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Replace the transcript for this recording ID and refresh the affected days and index.
    /// Once JSON is written, a projection error can be retried without duplicating the transcript.
    public func save(_ transcript: Transcript) throws {
        try save(transcript, wallClockAt: nil)
    }

    /// Resolve audio offsets through the recording's timeline and persist the resulting dates
    /// in JSON, so later saves, rebuilds and time-zone changes can regenerate daily exports.
    @discardableResult
    public func save(_ input: Transcript, sourceRevision: RecordingRevision? = nil,
                     wallClockAt: (@Sendable (TimeInterval) -> Date)?) throws -> Transcript {
        try writing { try write(input, sourceRevision: sourceRevision, wallClockAt: wallClockAt, quarantining: nil) }
    }

    /// `save`, moving the damaged record named by `damagedVersion` aside first, after the stamp is
    /// removed: a kill after the move leaves the record missing and the stamp absent, so the next read
    /// rebuilds and keeps the recording's words from the index.
    private func write(_ input: Transcript, sourceRevision: RecordingRevision?,
                       wallClockAt: (@Sendable (TimeInterval) -> Date)?, quarantining damagedVersion: String?) throws -> Transcript {
        try Task.checkCancellation()
        guard !input.recordingID.isEmpty, input.recordingStart.timeIntervalSinceReferenceDate.isFinite,
              input.segments.allSatisfy({
                  $0.startOffset.isFinite && $0.endOffset.isFinite && $0.startOffset >= 0
                      && $0.endOffset >= $0.startOffset && ($0.confidence?.isFinite ?? true)
              }) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        var transcript = try wallClockAt.map { try input.mappingWallClock($0) } ?? input
        if let sourceRevision { transcript.sourceRevision = sourceRevision }
        let data = try JSONEncoder().encode(transcript)
        let current = try ensureProjections()
        let index = try TranscriptIndex(url: database)
        let oldDays = try index.days(for: transcript.recordingID)
        let newDays = days(in: transcript)
        try Task.checkCancellation()
        try invalidateProjections("save.stamp.remove")
        privacyChanged()
        defer { privacyChanged() }
        if let damagedVersion { try moveAside(transcript.recordingID, version: damagedVersion) }
        try checkpoint("save.record.write")
        try data.write(to: file(for: transcript.recordingID), options: .atomic)
        // One transaction holds the words, their days and the affected days' summaries. An error closes
        // this connection and rolls it back. The stamp stays absent so the next operation rebuilds from
        // the JSON.
        try index.beginUpdates()
        try index.createPassageSchema()
        try index.update(transcript, days: newDays)
        try index.replacePassages(of: transcript.recordingID, with: passageRows(in: transcript),
                                  source: passageSource(of: transcript, savedAs: data))
        var affected: [TranscriptDay] = []
        for day in oldDays.union(newDays).sorted() {
            affected.append(try project(day, using: index))
        }
        try checkpoint("save.index.commit")
        try index.commitUpdates()
        indexGeneration &+= 1
        for day in affected {
            try export(day, removingStaleSummary: true)
        }
        if current { try writeStamp("save.stamp.write") }
        notifyObservers(affectedDays: oldDays.union(newDays), recordingID: transcript.recordingID)
        return transcript
    }

    public func transcript(for recordingID: String) throws -> Transcript? {
        let url = file(for: recordingID)
        do {
            return try Self.decode(Transcript.self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// The owner opened this recording or an exact local search result.
    /// Read the atomic file independently of projection work for other clips.
    /// This is never a source for a card, a hand-off or a privacy decision.
    public nonisolated func displayTranscript(for recordingID: String) async throws -> Transcript? {
        try Task.checkCancellation()
        let url = file(for: recordingID)
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        let value = try Self.decode(Transcript.self, from: data)
        try Task.checkCancellation()
        guard value.recordingID == recordingID, try Data(contentsOf: url) == data else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }

    /// The saved transcript and its version, read together. Read-only. Nil when none is saved; throws
    /// where `transcript(for:)` throws, for a file that cannot be read or decoded.
    public func snapshot(for recordingID: String) throws -> TranscriptSnapshot? {
        let data: Data
        do {
            data = try Data(contentsOf: file(for: recordingID))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        return TranscriptSnapshot(transcript: try Self.decode(Transcript.self, from: data),
                                  version: Self.version(of: data))
    }

    /// The current version of each saved transcript among `recordingIDs`, read in one actor call.
    /// Read-only. A recording with no saved transcript, or one that cannot be read, is left out, so it
    /// never matches a version read earlier.
    public func versions(of recordingIDs: Set<String>) -> [String: String] {
        fileVersions(of: recordingIDs)
    }

    /// Read-only previews can check the original atomic JSON without waiting for
    /// a bulk projection to finish. Writers and hand-offs use the actor above.
    package nonisolated func fileVersions(of recordingIDs: Set<String>) -> [String: String] {
        var result: [String: String] = [:]
        for id in recordingIDs {
            guard let data = try? Data(contentsOf: file(for: id)) else { continue }
            result[id] = Self.version(of: data)
        }
        return result
    }

    /// A day as `transcriptDay` reads it, with the snapshot of each transcript its passages came from,
    /// in one actor call. Throws where `transcriptDay` throws. Like `transcriptDay`, it first rebuilds
    /// the projections exactly as `main` does when they are out of date; otherwise it writes nothing.
    public func daySnapshot(_ day: String) throws -> TranscriptDaySnapshot {
        guard day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        try ensureProjections()
        return try read(day, using: TranscriptIndex(url: database), keepingSnapshots: true)
    }

    /// A schedule follows the phone even if the library is still indexed in its opening zone.
    /// Read all overlapping storage days in one actor turn, decoding each recording just once.
    package func daySnapshot(_ day: String, in zone: TimeZone?) throws -> TranscriptDaySnapshot {
        guard let zone else { return try daySnapshot(day) }
        guard let interval = Self.interval(of: day, in: zone) else { throw CocoaError(.fileReadInvalidFileName) }
        try ensureProjections()
        let index = try TranscriptIndex(url: database)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var cursor = interval.start
        var ids: Set<String> = []
        while cursor < interval.end {
            ids.formUnion(try index.recordings(for: dayFormat.string(from: cursor)))
            guard let next = calendar.dateInterval(of: .day, for: cursor)?.end, next > cursor else {
                throw CocoaError(.fileReadCorruptFile)
            }
            cursor = next
        }
        let result = try readPassages(in: ids, keepingSnapshots: true) { interval.start <= $0 && $0 < interval.end }
        let detail = TranscriptDay(day: day, passages: result.passages, summary: nil, fingerprint: result.fingerprint,
                                   shown: interval, timeZoneIdentifier: zone.identifier)
        return TranscriptDaySnapshot(day: detail, transcripts: result.snapshots)
    }

    func indexedRevisions() throws -> [String: RecordingRevision] {
        try ensureProjections()
        return try TranscriptIndex(url: database).revisions()
    }

    /// What automatic transcription read for a recording: the transcript, and the version of the bytes
    /// (nil when there is no file). A damaged file reads as no transcript, so a new transcript can replace
    /// it (after moving it aside): bytes that are not UTF-8, are not JSON, or name another recording.
    /// JSON this build cannot decode, such as a record a newer build wrote, throws as `transcript(for:)`
    /// does, and so does a file that cannot be read now.
    struct AutomaticRead: Sendable {
        let transcript: Transcript?
        let version: String?
        let damaged: Bool
    }

    func automaticRead(for recordingID: String) throws -> AutomaticRead {
        let data: Data
        do {
            data = try Data(contentsOf: file(for: recordingID))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AutomaticRead(transcript: nil, version: nil, damaged: false)
        }
        let damaged = AutomaticRead(transcript: nil, version: Self.version(of: data), damaged: true)
        guard Self.isUTF8(data), let object = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else {
            return damaged
        }
        if let named = (object as? [String: Any])?["recordingID"] as? String, named != recordingID { return damaged }
        let transcript = try Self.decode(Transcript.self, from: data)
        guard transcript.recordingID == recordingID else { return damaged }
        return AutomaticRead(transcript: transcript, version: damaged.version, damaged: false)
    }

    /// A manual transcription can complete while the queue is exporting or recognizing.
    /// Compare and save in one actor turn so the older operation cannot overwrite it: the file must be
    /// byte for byte what the queue read. A damaged file is moved aside, unchanged, before it is replaced;
    /// if that move fails, nothing is saved.
    func saveAutomatically(_ input: Transcript, recording: TranscriptionRecording,
                           replacing previous: AutomaticRead) throws -> Bool {
        let current = try automaticRead(for: recording.id)
        guard current.version == previous.version else {
            return current.transcript?.sourceRevision?.recognitionInput == recording.source.recognitionInput
        }
        _ = try writing {
            try write(input, sourceRevision: recording.source, wallClockAt: recording.wallClockAt,
                      quarantining: current.damaged ? current.version : nil)
        }
        return true
    }

    /// Move a damaged record to `recordings-damaged/<file name>.<version>.json`, unchanged. A copy with
    /// the same version is the same bytes, so then the record is only removed.
    private func moveAside(_ recordingID: String, version: String) throws {
        let source = file(for: recordingID)
        let destination = quarantine.appending(path: source.deletingPathExtension().lastPathComponent + "." + version + ".json")
        try checkpoint("save.quarantine")
        try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: true)
        if exists(destination) {
            try FileManager.default.removeItem(at: source)
        } else {
            try FileManager.default.moveItem(at: source, to: destination)
        }
    }

    public func autoTranscriptionStatus() throws -> AutoTranscriptionStatus {
        do {
            return try Self.decode(AutoTranscriptionStatus.self, from: Data(contentsOf: queueStatusFile))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AutoTranscriptionStatus()
        }
    }

    func saveStatus(_ status: AutoTranscriptionStatus, notify: Bool = true) throws {
        let data = try JSONEncoder().encode(status)
        try writing(endingWait: false) {
            try checkpoint("status.write")
            try data.write(to: queueStatusFile, options: .atomic)
        }
        if notify { notifyObservers(statusOnly: true) }
    }

    /// Yields immediately and after each committed change, coalescing slow consumers.
    public func updates(includeStatus: Bool = true, on day: String? = nil,
                        recordingID: String? = nil) -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in Task { await self?.stopObserving(id) } }
        observers[id] = Observer(stream: continuation, includeStatus: includeStatus, day: day, recordingID: recordingID)
        continuation.yield(())
        return stream
    }

    private func stopObserving(_ id: UUID) { observers.removeValue(forKey: id) }
    private func notifyObservers(statusOnly: Bool = false, affectedDays: Set<String>? = nil,
                                 recordingID: String? = nil) {
        for observer in observers.values where !statusOnly || observer.includeStatus {
            // Filter before coalescing. A later write to an unrelated date
            // must never overwrite a buffered update to the open day.
            if let day = observer.day, let affectedDays, !affectedDays.contains(day) { continue }
            if let wanted = observer.recordingID, affectedDays != nil, wanted != recordingID { continue }
            observer.stream.yield(())
        }
    }

    func updateQueuedCount(_ count: Int, recent: Int, coverage: TranscriptionCoverage) throws {
        var status = try autoTranscriptionStatus()
        if status.queuedCount == count, status.recentQueuedCount == recent {
            // A new download ID alone must not retry a failed disk write or
            // move the existing threshold for resuming after a full volume.
            guard status.coverage != coverage, !isWaitingForSpace() else { return }
        }
        status.queuedCount = count
        status.coverage = coverage
        status.recentQueuedCount = recent
        if count == 0 {
            status.engineUnavailableReason = nil
            status.recentInFlight = nil
        }
        try saveStatus(status)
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
    /// whose transcript is gone, or whose offsets no longer start a segment, is left out. Throws where
    /// `search` or `transcript(for:)` throws. Writes nothing beyond what `search` writes.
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

    public func conversationDays() throws -> [TranscriptCalendarDay] {
        try ensureProjections()
        return try TranscriptIndex(url: database).conversationDays()
    }

    /// A small, read-only first view. Never passed to summary generation or
    /// exported as a full day. Apply the normal date/receipt check to every JSON.
    public func latestSnapshot(on day: String, limit: Int) throws -> TranscriptDaySnapshot {
        guard let interval = Self.interval(of: day, in: timeZone),
              day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        try ensureProjections()
        let ids = try TranscriptIndex(url: database).latestRecordings(on: day, limit: min(8, limit))
        return try previewSnapshot(on: day, interval: interval, ids: ids)
    }

    /// The first screen after tapping a passage needs only its recording.
    /// Never start a projection rebuild, wait behind a daily export, or substitute
    /// a newer clip. Use the same JSON identity, date receipts and local-day
    /// boundary as the timeline. For a read-only, privacy-checked excerpt only.
    public nonisolated func openingSnapshot(on day: String, recordingID: String) async throws -> TranscriptDaySnapshot {
        try Task.checkCancellation()
        guard !recordingID.isEmpty, day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
              let interval = Self.interval(of: day, in: timeZone) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return try previewSnapshot(on: day, interval: interval, ids: [recordingID])
    }

    private nonisolated func previewSnapshot(on day: String, interval: DateInterval, ids: [String]) throws -> TranscriptDaySnapshot {
        let result = try readPassages(in: ids, keepingSnapshots: true) { interval.start <= $0 && $0 < interval.end }
        let detail = TranscriptDay(day: day, passages: result.passages, summary: nil, fingerprint: result.fingerprint,
                                   shown: interval, timeZoneIdentifier: timeZone.identifier)
        return TranscriptDaySnapshot(day: detail, transcripts: result.snapshots)
    }

    public func transcriptDay(_ day: String) throws -> TranscriptDay {
        guard day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        try ensureProjections()
        return try snapshot(day, using: TranscriptIndex(url: database))
    }

    /// A recording can grow while the model is generating. Commit only against the
    /// same passages, then project the atomic summary JSON into Markdown and SQLite.
    @discardableResult
    func saveSummary(_ summary: DailySummary, for original: TranscriptDay) throws -> Bool {
        let saved = try writing(endingWait: false) { try writeSummary(summary, for: original) }
        if saved { spaceWait = nil }
        return saved
    }

    private func writeSummary(_ summary: DailySummary, for original: TranscriptDay) throws -> Bool {
        guard original.day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let fresh = try ensureProjections()
        let index = try TranscriptIndex(url: database)
        let current = try snapshot(original.day, using: index)
        guard current.fingerprint == original.fingerprint, !current.passages.isEmpty else { return false }
        try Task.checkCancellation()
        try invalidateProjections("summary.stamp.remove")
        let saved = SavedDailySummary(fingerprint: current.fingerprint, summary: summary)
        let data = try JSONEncoder().encode(saved)
        privacyChanged()
        defer { privacyChanged() }
        try checkpoint("summary.write")
        try data.write(to: summaryFile(current.day), options: .atomic)
        try index.beginUpdates()
        let projected = try project(current.day, using: index)
        try checkpoint("summary.index.commit")
        try index.commitUpdates()
        indexGeneration &+= 1
        try export(projected, removingStaleSummary: true)
        if fresh { try writeStamp("summary.stamp.write") }
        notifyObservers(affectedDays: [current.day])
        return true
    }

    /// Recreate the SQLite database and the daily Markdown projections from the saved JSON, keeping
    /// the words of any recording whose JSON is missing or no longer decodes. The index in place is
    /// untouched until the new one is complete; if the rebuild fails, it is still there.
    ///
    /// When the volume lacks room for the new index (the readable index in place's size plus
    /// `rebuildReserve`), it throws `fileWriteOutOfSpace` having changed nothing but removing a staging
    /// index an earlier rebuild left; the stamp stays as it was.
    public func rebuild() throws {
        rebuildAttempts += 1
        do {
            try rebuildProjections()
            deferredRebuild = nil
            spaceWait = nil
        } catch is CancellationError {
            throw CancellationError()
        } catch is RebuildDoesNotFit {
            // Too little room for a rebuild says nothing about smaller writes, so charging does not wait.
            deferredRebuild = DeferredRebuild(at: .now, freeSpace: realFreeSpace())
            throw CocoaError(.fileWriteOutOfSpace)
        } catch {
            deferredRebuild = DeferredRebuild(at: .now, freeSpace: realFreeSpace())
            if meansOutOfSpace(error) { waitForSpace() }
            throw error
        }
    }

    private func rebuildProjections() throws {
        try Task.checkCancellation()
        // An earlier rebuild's leftovers go first, so their space counts as free.
        for url in sqliteFiles(of: staging) where exists(url) {
            try checkpoint("rebuild.staging.remove")
            try removeIfExists(url)
        }
        try requireRoomForRebuild()
        try invalidateProjections("rebuild.stamp.remove")
        // A rebuild that fails removes its partial index, so the space it took is free for other writes.
        var swapped = false
        defer {
            if !swapped { for url in sqliteFiles(of: staging) { try? removeIfExists(url) } }
        }
        let projected = try buildStaging()
        // A journal left by the index in place was rolled back when its words were read, or that index
        // could not be read at all. Either way it must not be applied to the new index.
        for url in sqliteFiles(of: database).dropFirst() where exists(url) {
            try checkpoint("rebuild.journal.remove")
            try removeIfExists(url)
        }
        try checkpoint("rebuild.swap")
        guard rename(staging.path, database.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        swapped = true
        indexGeneration &+= 1
        var allDays: Set<String> = []
        for day in projected {
            try Task.checkCancellation()
            try export(day, removingStaleSummary: false)
            allDays.insert(day.day)
        }
        let exports = try FileManager.default.contentsOfDirectory(at: markdown, includingPropertiesForKeys: nil)
        for url in exports.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where url.lastPathComponent.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}\.md/) != nil {
            if !allDays.contains(url.deletingPathExtension().lastPathComponent) {
                try checkpoint("rebuild.export.remove")
                try removeIfExists(url)
            }
        }
        try writeStamp("rebuild.stamp.write")
        notifyObservers()
    }

    /// Fill the staging index from every record that reads and decodes under its own name, then carry
    /// over the index in place's words for every other recording it holds, in one transaction. Returns
    /// each day's projection for the exports. The staging connection is closed on return.
    private func buildStaging() throws -> [TranscriptDay] {
        try checkpoint("rebuild.staging.write")
        let index = try TranscriptIndex(url: staging)
        try index.createSchema()
        try index.createPassageSchema()
        try index.beginUpdates()
        // In the same transaction as the rows: only a rebuild writes every transcript's passages.
        try index.markPassagesComplete()
        var indexed: Set<String> = []
        var allDays: Set<String> = []
        let files = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for url in files {
            try Task.checkCancellation()
            // A file that cannot be read now (locked, protected, an I/O error) stops the rebuild, so it
            // is tried again later. Only a file that reads in full and fails to decode, or names another
            // recording, is invalid: it is skipped and its words stay only if the index held them.
            let data = try Data(contentsOf: url)
            guard let transcript = try? Self.decode(Transcript.self, from: data),
                  file(for: transcript.recordingID).lastPathComponent == url.lastPathComponent else { continue }
            let days = days(in: transcript)
            try index.update(transcript, days: days)
            try index.replacePassages(of: transcript.recordingID, with: passageRows(in: transcript),
                                      source: passageSource(of: transcript, savedAs: data))
            indexed.insert(transcript.recordingID)
            allDays.formUnion(days)
        }
        for words in try wordsOnlyInIndexInPlace(excluding: indexed) {
            try Task.checkCancellation()
            try index.carryOver(words)
        }
        var projected: [TranscriptDay] = []
        for day in allDays.sorted() {
            try Task.checkCancellation()
            projected.append(try project(day, using: index))
        }
        try checkpoint("rebuild.staging.commit")
        try index.commitUpdates()
        return projected
    }

    /// The new index holds about what the readable index in place holds, written in one transaction
    /// with a small journal: it needs that index's size plus `rebuildReserve` free. With no readable
    /// index in place there is nothing to carry over and nothing else serves reads, so it is not checked:
    /// the rebuild is tried, and removes its partial index if the disk fills.
    private func requireRoomForRebuild() throws {
        guard checksRoomBeforeRebuild, let free = freeSpace(), indexInPlaceIsReadable() else { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: database.path))?[.size] as? Int64 ?? 0
        // An index a rebuild has not yet filled with passages (written before phase 3a, perhaps with one
        // save's passages since) will hold each word about twice. Only a rebuild marks the passages
        // complete, so a save's few rows never lower this (review round 1, F2).
        let hasPassages = (try? TranscriptIndex(url: database, create: false).passagesComplete()) == true
        if free < size * (hasPassages ? 1 : 2) + Self.rebuildReserve { throw RebuildDoesNotFit() }
    }

    /// The index in place's words for each recording it holds that is not in `indexed`. Read-only,
    /// apart from SQLite rolling back a transaction a kill left behind. Recordings are listed by
    /// scanning the table and their words read by row, so damage to the table's UNIQUE index hides
    /// nothing. Damage partway through the listing keeps the recordings listed before it; a recording
    /// whose words can never be read back (damaged or truncated) is skipped and the rest are kept. Any
    /// other failure throws, so the rebuild is retried.
    private func wordsOnlyInIndexInPlace(excluding indexed: Set<String>) throws -> [IndexedWords] {
        guard exists(database) else { return [] }
        let index: TranscriptIndex
        do {
            index = try TranscriptIndex(url: database, create: false)
        } catch let failure as SQLiteFailure where failure.meansUnreadableIndex {
            return []
        }
        var rows: [(row: Int64, id: String)] = []
        do {
            try index.recordingRows { rows.append(($0, $1)) }
        } catch let failure as SQLiteFailure where failure.meansUnreadableIndex {}
        var result: [IndexedWords] = []
        for (row, id) in rows where !indexed.contains(id) {
            do {
                if let words = try index.words(atRow: row, of: id) { result.append(words) }
            } catch let failure as SQLiteFailure where failure.meansUnreadableIndex {
                continue
            }
        }
        return result
    }

    /// Recordings whose words a rebuild carried over from the previous index (`carried_over`).
    func carriedOverRecordings() throws -> [String] {
        try ensureProjections()
        return try TranscriptIndex(url: database).carriedOver()
    }

    /// Whether the index holds recordings whose words a rebuild carried over from the previous index:
    /// they have no passages or days, so only `search` reads them. Ask asks before saying a scoped
    /// question's matches are all Private.
    public func hasCarriedOverRecordings() throws -> Bool {
        try ensureProjections()
        return try TranscriptIndex(url: database).hasCarriedOver()
    }

    /// Whether the projections are current. When they are not, rebuild; when the rebuild fails, keep
    /// using the index in place if it can be read, so search and days keep working, and report false
    /// so no write marks the projections current.
    ///
    /// After a failed rebuild, it does not retry on every call: it waits until `retryInterval` passes or
    /// free space grows by `retryGrowth` (an explicit `rebuild()` always tries). With no readable index in
    /// place, it always tries.
    @discardableResult
    func ensureProjections() throws -> Bool {
        if (try? Data(contentsOf: projectionStamp)) == stampContents && exists(database) { return true }
        if let deferredRebuild, !shouldRetry(deferredRebuild), indexInPlaceIsReadable() { return false }
        do {
            try rebuild()
            return true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard indexInPlaceIsReadable() else { throw error }
            return false
        }
    }

    private func indexInPlaceIsReadable() -> Bool {
        exists(database) && (try? TranscriptIndex(url: database, create: false).checkReadable()) != nil
    }

    private func shouldRetry(_ deferred: DeferredRebuild) -> Bool {
        if ContinuousClock.now - deferred.at >= Self.retryInterval { return true }
        guard let before = deferred.freeSpace, let now = realFreeSpace() else { return false }
        return now >= before + Self.retryGrowth
    }

    /// True when a write really failed because the disk was full (a save, a summary, the queue's status
    /// file, or a rebuild partway through) and free space has not grown by `retryGrowth` since, so a
    /// charging run could not make progress (#36). The wait ends on free space, never on the clock; a
    /// save or rebuild that succeeds also ends it. A rebuild refused up front for lack of room does not
    /// start a wait: smaller writes may still fit. Writes no file. `package` so the conversation cards'
    /// charging step (`ConversationChargeRun`) waits too.
    package func isWaitingForSpace() -> Bool {
        guard let spaceWait else { return false }
        guard let now = realFreeSpace(), now < spaceWait + Self.retryGrowth else {
            self.spaceWait = nil
            return false
        }
        return true
    }

    /// Wait from the bytes actually free now. When the volume reports none, there is nothing to wait on.
    private func waitForSpace() {
        spaceWait = realFreeSpace()
    }

    /// Whether a write failed because the disk is full. SQLite retries a create that fails read-only,
    /// so a full disk's failure to create a file (`SQLITE_CANTOPEN`) usually carries ENOENT, not ENOSPC;
    /// it counts as full when less than `retryGrowth` is actually free.
    func meansOutOfSpace(_ error: any Error) -> Bool {
        if Self.isOutOfSpace(error) { return true }
        guard let failure = error as? SQLiteFailure, failure.meansCannotOpen, let free = realFreeSpace() else { return false }
        return free < Self.retryGrowth
    }

    /// Run a write. When it fails because the disk is full, charging waits for space; when it succeeds
    /// and `endingWait`, the wait ends.
    private func writing<T>(endingWait: Bool = true, _ body: () throws -> T) throws -> T {
        do {
            let result = try body()
            if endingWait { spaceWait = nil }
            return result
        } catch {
            if meansOutOfSpace(error) { waitForSpace() }
            throw error
        }
    }

    static func isOutOfSpace(_ error: any Error) -> Bool {
        if let failure = error as? SQLiteFailure { return failure.meansFull }
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteOutOfSpace { return true }
        let ns = error as NSError
        return ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC)
    }

    private func invalidateProjections(_ step: String) throws {
        guard exists(projectionStamp) else { return }
        try checkpoint(step)
        try removeIfExists(projectionStamp)
    }

    private func writeStamp(_ step: String) throws {
        try checkpoint(step)
        try stampContents.write(to: projectionStamp, options: .atomic)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// A SQLite database file followed by the files SQLite may keep beside it.
    private func sqliteFiles(of url: URL) -> [URL] {
        [url] + ["-journal", "-wal", "-shm"].map {
            url.deletingLastPathComponent().appending(path: url.lastPathComponent + $0)
        }
    }

    private func removeIfExists(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    private nonisolated func file(for recordingID: String) -> URL {
        let digest = SHA256.hash(data: Data(recordingID.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return records.appending(path: name + ".json")
    }

    /// Decode JSON read from disk. Bytes that are not UTF-8 are refused before the decoder sees them.
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard isUTF8(data) else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(type, from: data)
    }

    static func isUTF8(_ data: Data) -> Bool {
        var decoder = UTF8()
        var iterator = data.makeIterator()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue: continue
            case .emptyInput: return true
            case .error: return false
            }
        }
    }

    private func days(in transcript: Transcript) -> Set<String> {
        guard hasCalendarDate(transcript) else { return [] }
        let dates = transcript.segments.compactMap { segment in
            segment.text.contains(where: { !$0.isWhitespace }) ? transcript.startDate(for: segment) : nil
        }
        return Set(dates.map { dayFormat.string(from: $0) })
    }

    private func summaryFile(_ day: String) -> URL { summaries.appending(path: day + ".json") }

    static func version(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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

    private func snapshot(_ day: String, using index: TranscriptIndex) throws -> TranscriptDay {
        try read(day, using: index, keepingSnapshots: false).day
    }

    /// Keep the full transcript for passage ordinals and version checks, but only for recordings
    /// contributing to this day. A record that names another recording fails like a decoding error.
    private nonisolated func readPassages(in ids: some Sequence<String>, keepingSnapshots: Bool, including: (Date) -> Bool) throws
        -> (passages: [DailyPassage], snapshots: [String: TranscriptSnapshot], fingerprint: String) {
        var passages: [DailyPassage] = []
        var snapshots: [String: TranscriptSnapshot] = [:]
        for id in ids {
            try Task.checkCancellation()
            let data = try Data(contentsOf: file(for: id))
            let transcript = try Self.decode(Transcript.self, from: data)
            guard transcript.recordingID == id else { throw CocoaError(.fileReadCorruptFile) }
            guard hasCalendarDate(transcript) else { continue }
            let before = passages.count
            for segment in transcript.segments {
                let date = transcript.startDate(for: segment)
                guard including(date) else { continue }
                let text = segment.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                if !text.isEmpty {
                    passages.append(DailyPassage(recordingID: id, offset: segment.startOffset, date: date, text: text))
                }
            }
            if keepingSnapshots && passages.count > before {
                snapshots[id] = TranscriptSnapshot(transcript: transcript, version: Self.version(of: data))
            }
        }
        passages.sort { ($0.date, $0.recordingID, $0.offset, $0.text) < ($1.date, $1.recordingID, $1.offset, $1.text) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digest = SHA256.hash(data: try encoder.encode(passages))
        return (passages, snapshots, Data(digest).base64EncodedString())
    }

    /// Only a day grouped by the library's zone can use the saved daily summary.
    private func read(_ day: String, using index: TranscriptIndex, keepingSnapshots: Bool) throws -> TranscriptDaySnapshot {
        let interval = Self.interval(of: day, in: timeZone)
        let (passages, snapshots, fingerprint) = try readPassages(in: index.recordings(for: day), keepingSnapshots: keepingSnapshots) {
            // Avoid formatting a date for every passage on every save and tap.
            // Use the same local, half-open day as the bounded preview.
            guard let interval else { return dayFormat.string(from: $0) == day }
            return interval.start <= $0 && $0 < interval.end
        }
        let saved: SavedDailySummary?
        do {
            // A read error throws (try again later); only bytes that do not decode count as none.
            let data = try Data(contentsOf: summaryFile(day))
            saved = try? Self.decode(SavedDailySummary.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { saved = nil }
        let detail = TranscriptDay(day: day, passages: passages, summary: saved?.fingerprint == fingerprint ? saved?.summary : nil,
                                   fingerprint: fingerprint, shown: interval,
                                   timeZoneIdentifier: timeZone.identifier)
        return TranscriptDaySnapshot(day: detail, transcripts: snapshots)
    }

    /// Read a day and set its summary's search row, inside the caller's transaction.
    private func project(_ day: String, using index: TranscriptIndex) throws -> TranscriptDay {
        let current = try snapshot(day, using: index)
        try index.replaceSummary(current.summary, for: day)
        return current
    }

    /// Write a projected day's Markdown, or remove it when the day has no passages. A save also removes
    /// a summary that no longer matches the day's passages, as on `main`; a rebuild leaves it.
    private func export(_ current: TranscriptDay, removingStaleSummary: Bool) throws {
        let day = current.day
        let destination = markdown.appending(path: day + ".md")
        if removingStaleSummary, current.summary == nil, exists(summaryFile(day)) {
            try checkpoint("export.summary.remove")
            try removeIfExists(summaryFile(day))
        }
        guard !current.passages.isEmpty else {
            if exists(destination) {
                try checkpoint("export.remove")
                try removeIfExists(destination)
            }
            return
        }
        var document = "# \(day)\n"
        if let summary = current.summary {
            document += "\n## Summary\n\n_\(summary.engine.rawValue)_\n\n\(summary.text)\n\n## Passages\n"
        }
        for paragraph in current.passages {
            document += "\n**\(timeFormat.string(from: paragraph.date))** \(paragraph.text)\n"
        }
        try checkpoint("export.write")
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
