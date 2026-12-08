import CryptoKit
import Foundation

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
public actor TranscriptStore {
    /// Free space every write leaves untouched, on top of what the write itself needs. `main`'s save is
    /// not atomic on a full disk: it replaces the JSON and drops the projection stamp before SQLite and
    /// Markdown, so running out of space part-way loses words. A write is refused before it starts
    /// unless this much is free beyond its own estimate (`requireFreeSpace`). 64 MiB is far more than
    /// the stamp, a day's Markdown, a summary, SQLite's temporary files and the queue's status file
    /// need, and small beside any iPhone's storage; each write adds its own size on top.
    public static let freeSpaceReserve: Int64 = 64 << 20

    private let root: URL
    private var reserve = TranscriptStore.freeSpaceReserve
    private var availableSpace: @Sendable (URL) -> Int64? = TranscriptStore.availableCapacity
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

    /// `save`, as `main`'s `save` does it, with refusals before anything is written: a malformed
    /// transcript (`Transcript.isWellFormed`, a superset of `main`'s check), too little free space
    /// (`requireFreeSpace`: eight times the record plus the search database, beyond the reserve), and a
    /// transcript from an incomplete read of fewer pages than the saved one (`refuseIncompleteRead`). A
    /// damaged or mismatched record, or dirty projections, behave exactly as on `main`.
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
        let index = try TranscriptIndex(url: database)
        let oldDays = try index.days(for: transcript.recordingID)
        let newDays = days(in: transcript)
        try Task.checkCancellation()
        try invalidateProjections()
        // At the authoritative write, before any projection work: a save whose projections then fail
        // has still changed the transcript.
        privacyChanged()
        defer { privacyChanged() }
        try data.write(to: target, options: .atomic)
        // An error closes this connection and rolls back its transaction. The dirty
        // projection stamp remains absent so the next operation can replay the JSON.
        try index.beginUpdates()
        try index.update(transcript, days: newDays)
        try index.commitUpdates()
        for day in oldDays.union(newDays) {
            try writeMarkdown(for: day, using: index)
        }
        try stampContents.write(to: projectionStamp, options: .atomic)
        notifyObservers()
        return transcript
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
                _ = try snapshot(for: id)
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
    /// (`damagedRecordIDs`, held in memory only).
    public func autoTranscriptionStatus() throws -> AutoTranscriptionStatus {
        var status: AutoTranscriptionStatus
        do {
            status = try JSONDecoder().decode(AutoTranscriptionStatus.self, from: Data(contentsOf: queueStatusFile))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            status = AutoTranscriptionStatus()
        }
        status.damagedRecordIDs = damagedRecordIDs
        return status
    }

    /// Writes `main`'s fields; the damage list stays in memory.
    func saveStatus(_ status: AutoTranscriptionStatus) throws {
        damagedRecordIDs = status.damagedRecordIDs
        try JSONEncoder().encode(status).write(to: queueStatusFile, options: .atomic)
        notifyObservers()
    }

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

    /// As on `main`, the status file is written only when the count changes. A change in the damaged
    /// records only updates memory and tells observers.
    func updateQueuedCount(_ count: Int, damagedRecordIDs damaged: [String]?) throws {
        var status = try autoTranscriptionStatus()
        if status.queuedCount != count {
            status.queuedCount = count
            status.damagedRecordIDs = damaged
            try saveStatus(status)
        } else if damagedRecordIDs != damaged {
            damagedRecordIDs = damaged
            notifyObservers()
        }
    }

    /// Whether free space is above the reserve and the search database's size, the least any write
    /// needs (`requireFreeSpace`). Below it every write would be refused, so the queue asks for no
    /// charging wake and starts no run.
    public func hasRoomToWrite() -> Bool {
        (try? requireFreeSpace(for: databaseBytes())) != nil
    }

    /// Sets the reserve, and optionally how free space is read. Tests only.
    func useFreeSpace(reserve: Int64, available: (@Sendable (URL) -> Int64?)? = nil) {
        self.reserve = reserve
        if let available { availableSpace = available }
    }

    /// Refuses with `TranscriptSaveRefusal.notEnoughSpace`, before anything is written, unless the
    /// store's volume has `bytes` free beyond the reserve. Free space that cannot be read refuses too.
    private func requireFreeSpace(for bytes: Int64) throws {
        let (needed, overflow) = reserve.addingReportingOverflow(max(0, bytes))
        guard !overflow, let free = availableSpace(root), free >= needed else { throw TranscriptSaveRefusal.notEnoughSpace }
    }

    /// Free space on `url`'s volume: on Apple platforms what the system can make available for an
    /// important write (`volumeAvailableCapacityForImportantUsage`), else the volume's available
    /// capacity; elsewhere the file system's free size (`statvfs`).
    static func availableCapacity(_ url: URL) -> Int64? {
        #if canImport(Darwin)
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

    /// A recording can grow while the model is generating. Commit only against the
    /// same passages, then project the atomic summary JSON into Markdown and SQLite.
    @discardableResult
    func saveSummary(_ summary: DailySummary, for original: TranscriptDay) throws -> Bool {
        let current = try transcriptDay(original.day)
        guard current.fingerprint == original.fingerprint, !current.passages.isEmpty else { return false }
        try Task.checkCancellation()
        let saved = SavedDailySummary(fingerprint: current.fingerprint, summary: summary)
        let data = try JSONEncoder().encode(saved)
        try requireFreeSpace(for: 8 * Int64(data.count) + databaseBytes())
        try invalidateProjections()
        privacyChanged()
        defer { privacyChanged() }
        try data.write(to: summaryFile(current.day), options: .atomic)
        let index = try TranscriptIndex(url: database)
        try writeMarkdown(for: current.day, using: index)
        try stampContents.write(to: projectionStamp, options: .atomic)
        notifyObservers()
        return true
    }

    /// Recreate the SQLite database and the daily Markdown projections from the saved JSON. A record
    /// that cannot be read stops it, as on `main`. It does not start, and so deletes nothing, unless
    /// twice the saved records, the exports and the database fit in free space beyond the reserve.
    public func rebuild() throws {
        try Task.checkCancellation()
        try requireFreeSpace(for: 2 * bytes(in: records) + bytes(in: markdown) + databaseBytes())
        try invalidateProjections()
        try removeIfExists(database)
        for suffix in ["-journal", "-wal", "-shm"] {
            try removeIfExists(database.deletingLastPathComponent().appending(path: database.lastPathComponent + suffix))
        }
        let index = try TranscriptIndex(url: database)
        try index.createSchema()
        var allDays: Set<String> = []
        let files = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
        try index.beginUpdates()
        for url in files where url.pathExtension == "json" {
            try Task.checkCancellation()
            let transcript = try decodeTranscript(Data(contentsOf: url))
            let days = days(in: transcript)
            try index.update(transcript, days: days)
            allDays.formUnion(days)
        }
        try index.commitUpdates()
        for day in allDays {
            try Task.checkCancellation()
            try writeMarkdown(for: day, using: index)
        }
        let exports = try FileManager.default.contentsOfDirectory(at: markdown, includingPropertiesForKeys: nil)
        for url in exports where url.lastPathComponent.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}\.md/) != nil {
            if !allDays.contains(url.deletingPathExtension().lastPathComponent) {
                try removeIfExists(url)
            }
        }
        try stampContents.write(to: projectionStamp, options: .atomic)
        notifyObservers()
    }

    private func ensureProjections() throws {
        if (try? Data(contentsOf: projectionStamp)) != stampContents
            || !FileManager.default.fileExists(atPath: database.path) {
            try rebuild()
        }
    }

    private func invalidateProjections() throws { try removeIfExists(projectionStamp) }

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
    /// for (`daySnapshot`); otherwise each is read as `main` reads it and dropped once its passages are taken.
    private func read(_ day: String, using index: TranscriptIndex, keepingSnapshots: Bool) throws -> TranscriptDaySnapshot {
        var passages: [DailyPassage] = []
        var snapshots: [String: TranscriptSnapshot] = [:]
        for id in try index.recordings(for: day) {
            try Task.checkCancellation()
            let data = try Data(contentsOf: file(for: id))
            let transcript = try decodeTranscript(data)
            if keepingSnapshots { snapshots[id] = TranscriptSnapshot(transcript: transcript, version: Self.version(of: data)) }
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

    private func writeMarkdown(for day: String, using index: TranscriptIndex) throws {
        let destination = markdown.appending(path: day + ".md")
        let current = try snapshot(day, using: index)
        try index.replaceSummary(current.summary, for: day)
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
