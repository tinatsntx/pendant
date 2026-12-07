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

    public var errorDescription: String? {
        switch self {
        case .fullerTranscriptKept: "Some of this recording can't be read right now, so Keeper kept the fuller transcript."
        }
    }
}

/// Use a single store per directory. JSON is authoritative. Markdown and the search index
/// are regenerated if a projection update was interrupted.
public actor TranscriptStore {
    private let records: URL
    /// Transcripts replaced by a save that would otherwise lose words: one made from fewer pages after
    /// a confirmed regrouping, or a damaged file. Kept, never read back; the owner can recover them.
    private let replaced: URL
    private let markdown: URL
    private let summaries: URL
    private let database: URL
    private let projectionStamp: URL
    private var stampContents: Data
    private let queueStatusFile: URL
    private var dayFormat: DateFormatter
    private var timeFormat: DateFormatter
    /// The zone days and times are named in. `setTimeZone` changes it.
    public private(set) var timeZone: TimeZone
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
    /// Called synchronously at every write that changes what a transcript or a day's note says (a
    /// transcript's JSON, a daily summary) or which day a passage is on (a zone change), before the
    /// write and after it, before any projection work. Keeper advances its privacy epoch here, so text
    /// read before a save is refused at the last check before it leaves.
    private let privacyChanged: @Sendable () -> Void
    /// How many saved transcripts the last rebuild left out of the search index and the daily exports
    /// because they cannot be decoded (a truncated file, a missing field) or no longer pass
    /// `Transcript.isWellFormed` (an offset Keeper now refuses). Their JSON is kept as it is.
    public private(set) var recordsLeftOut = 0

    public init(directory: URL, timeZone: TimeZone = .current, privacyChanged: @escaping @Sendable () -> Void = {}) throws {
        guard directory.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        records = directory.appending(path: "recordings", directoryHint: .isDirectory)
        replaced = directory.appending(path: "replaced", directoryHint: .isDirectory)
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

    /// Names days and times in another zone, as when the iPhone changes time zone while the store is
    /// open, and rebuilds the day index and exports in it. Observers are told, so open screens reload.
    /// The zone changes only once the rebuild has finished: if it fails or is cancelled, the store
    /// keeps naming days in its old zone (its projections are rebuilt in that zone on next use) and a
    /// later call tries again.
    public func setTimeZone(_ zone: TimeZone) throws {
        guard zone.identifier != timeZone.identifier else { return }
        // Days now hold other passages.
        privacyChanged()
        defer { privacyChanged() }
        let previous = (timeZone, dayFormat, timeFormat, stampContents)
        dayFormat = Self.formatter("yyyy-MM-dd", timeZone: zone)
        timeFormat = Self.formatter("HH:mm:ss", timeZone: zone)
        stampContents = Data(("3 " + zone.identifier).utf8)
        do {
            try rebuild()
        } catch {
            (timeZone, dayFormat, timeFormat, stampContents) = previous
            throw error
        }
        timeZone = zone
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
    /// `wallClockSpan` is the page clock's bounds (`Recording.wallClockSpan`), kept as
    /// `Transcript.wallClockBounds` so Private days are judged against the audio's real extent.
    /// `sourceAudio` is the archive audio the transcript was made from, kept as `Transcript.sourceAudio`.
    @discardableResult
    public func save(_ input: Transcript, sourceRevision: RecordingRevision? = nil,
                     wallClockAt: (@Sendable (TimeInterval) -> Date)?,
                     wallClockSpan: DateInterval? = nil, sourceAudio: TranscriptAudioRange? = nil,
                     unreadablePages: [ClosedRange<UInt32>]? = nil) throws -> Transcript {
        try commit(input, sourceRevision: sourceRevision, wallClockAt: wallClockAt, wallClockSpan: wallClockSpan,
                   sourceAudio: sourceAudio, unreadablePages: unreadablePages, automatic: false)
    }

    /// `save`, for a manual save (`automatic` false) or automatic transcription (true). An automatic
    /// save never replaces a damaged record: it throws `DamagedRecord`, and nothing is written. A manual
    /// save over one keeps the damaged JSON in `replaced`, and the Markdown of each day it may still
    /// hold words on in `replaced/markdown`, before anything is written.
    private func commit(_ input: Transcript, sourceRevision: RecordingRevision?,
                        wallClockAt: (@Sendable (TimeInterval) -> Date)?, wallClockSpan: DateInterval?,
                        sourceAudio: TranscriptAudioRange?, unreadablePages: [ClosedRange<UInt32>]?,
                        automatic: Bool) throws -> Transcript {
        try Task.checkCancellation()
        guard input.isWellFormed else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        var transcript = try wallClockAt.map { try input.mappingWallClock($0) } ?? input
        if let sourceRevision { transcript.sourceRevision = sourceRevision }
        if let wallClockSpan, wallClockSpan.start.timeIntervalSinceReferenceDate.isFinite,
           wallClockSpan.end.timeIntervalSinceReferenceDate.isFinite {
            transcript.wallClockBounds = wallClockSpan
        }
        if let sourceAudio { transcript.sourceAudio = sourceAudio }
        let target = file(for: transcript.recordingID)
        let previous = try replacedBytes(at: target, by: transcript.sourceRevision, unreadablePages: unreadablePages)
        if previous?.damaged == true, automatic { throw DamagedRecord() }
        let data = try JSONEncoder().encode(transcript)
        try ensureProjections()
        let index = try TranscriptIndex(url: database)
        let oldDays = try index.days(for: transcript.recordingID)
        let newDays = days(in: transcript)
        try Task.checkCancellation()
        if previous?.damaged == true {
            // Its words may survive only in the Markdown of the days the index listed it on, or, if a
            // rebuild already left it out, of any day.
            let days = oldDays.isEmpty ? try exportedDays() : oldDays
            for day in days { try keepMarkdown(markdown.appending(path: day + ".md"), damaged: [target.lastPathComponent]) }
        }
        try invalidateProjections()
        // At the authoritative write, before any projection work: a save whose projections then fail
        // has still changed the transcript.
        privacyChanged()
        defer { privacyChanged() }
        if let previous { try keepReplaced(previous.data, of: target) }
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
    /// `TranscriptSaveRefusal.fullerTranscriptKept`. A confirmed regrouping (the scan read every page the
    /// saved transcript covered, and the recording is now shorter) may replace it; the saved file is then
    /// returned to be kept in `replaced`, as is a damaged file (`damaged` true). Nil when nothing needs
    /// keeping; a missing file is not damaged.
    private func replacedBytes(at target: URL, by revision: RecordingRevision?,
                               unreadablePages: [ClosedRange<UInt32>]?) throws -> (data: Data, damaged: Bool)? {
        let data: Data
        do {
            data = try Data(contentsOf: target)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        let current: Transcript
        do {
            current = try decodeSnapshot(data).transcript
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {
            return (data, true)
        }
        guard let revision, let old = current.sourceRevision, revision.coversFewerPages(than: old) else { return nil }
        if revision.isIncompleteRead(of: old, unreadablePages: unreadablePages) { throw TranscriptSaveRefusal.fullerTranscriptKept }
        return (data, false)
    }

    /// An automatic save found the saved record damaged and wrote nothing.
    struct DamagedRecord: Error {}

    private func keepReplaced(_ data: Data, of target: URL) throws {
        try FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        let name = target.deletingPathExtension().lastPathComponent + "-\(stamp)-\(UUID().uuidString).json"
        try data.write(to: replaced.appending(path: name), options: .atomic)
    }

    /// The days with a Markdown export.
    private func exportedDays() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(at: markdown, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}\.md/) != nil }
            .map { $0.deletingPathExtension().lastPathComponent })
    }

    /// Keeps a day's Markdown export in `replaced/markdown` before it is rewritten without the words of
    /// the damaged records named (their record file names). One copy per day and set of damaged records:
    /// the first, which still holds their words; later rewrites of that day keep nothing more.
    private func keepMarkdown(_ url: URL, damaged records: [String]) throws {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        }
        let folder = replaced.appending(path: "markdown", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = Self.version(of: Data(records.sorted().joined(separator: "\n").utf8)).prefix(16)
        let destination = folder.appending(path: url.deletingPathExtension().lastPathComponent + "-" + key + ".md")
        guard !FileManager.default.fileExists(atPath: destination.path) else { return }
        try data.write(to: destination, options: .atomic)
    }

    /// Whether a rebuild already kept every export for this set of left-out records.
    private func keptAllExports(for records: [String]) throws -> Bool {
        FileManager.default.fileExists(atPath: keptAllMarker(for: records).path)
    }

    private func markKeptAllExports(for records: [String]) throws {
        let marker = keptAllMarker(for: records)
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(records.sorted().joined(separator: "\n").utf8).write(to: marker, options: .atomic)
    }

    private func keptAllMarker(for records: [String]) -> URL {
        let key = Self.version(of: Data(records.sorted().joined(separator: "\n").utf8)).prefix(16)
        return replaced.appending(path: "markdown", directoryHint: .isDirectory).appending(path: ".rebuild-" + key)
    }

    /// Daily Markdown exports kept because a damaged record's words would otherwise have been lost
    /// (`keepMarkdown`), by name.
    public func replacedMarkdown() throws -> [URL] {
        let folder = replaced.appending(path: "markdown", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// The saved transcripts replaced by a save that would otherwise have lost words, oldest name first.
    public func replacedTranscripts() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: replaced.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: replaced, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public func transcript(for recordingID: String) throws -> Transcript? {
        try snapshot(for: recordingID)?.transcript
    }

    /// The saved transcript and its version, read together. Nil when none is saved. Throws for a file
    /// that cannot be read or holds a malformed transcript (`Transcript.isWellFormed`).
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
        return try read(day, using: TranscriptIndex(url: database))
    }

    func indexedRevisions() throws -> [String: RecordingRevision] {
        try ensureProjections()
        return try TranscriptIndex(url: database).revisions()
    }

    /// How an automatic save ended.
    enum AutomaticSave: Equatable, Sendable {
        /// This recording's transcript of this revision is saved, now or already.
        case saved
        /// Not saved: a fuller or newer transcript is kept.
        case kept
        /// Not saved: the saved record is damaged, and it is never replaced automatically.
        case damaged
    }

    /// A manual transcription can complete while the queue is exporting or recognizing.
    /// Compare and save in one actor turn so the older operation cannot overwrite it. Never replaces a
    /// transcript made from more of the recording's pages (`RecordingRevision.coversFewerPages`), and
    /// never a damaged record, read as damaged, not missing, at every step.
    func saveAutomatically(_ input: Transcript, recording: TranscriptionRecording,
                           replacing previous: Transcript?) throws -> AutomaticSave {
        let current: Transcript?
        switch try savedRecord(for: recording.id) {
        case .damaged: return .damaged
        case .missing: current = nil
        case .readable(let transcript): current = transcript
        }
        guard current == previous else { return current?.sourceRevision == recording.source ? .saved : .kept }
        do {
            try commit(input, sourceRevision: recording.source, wallClockAt: recording.wallClockAt,
                       wallClockSpan: recording.wallClockSpan, sourceAudio: recording.sourceAudio,
                       unreadablePages: recording.unreadablePages, automatic: true)
        } catch TranscriptSaveRefusal.fullerTranscriptKept {
            return .kept
        } catch is DamagedRecord {
            return .damaged
        }
        return .saved
    }

    /// A saved record as read for a commit decision.
    enum SavedRecord: Equatable, Sendable {
        case missing
        /// It does not decode or is malformed (`Transcript.isWellFormed`).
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

    /// Which of `recordingIDs` have a saved record that the index leaves out (damaged or malformed):
    /// automatic transcription skips them and counts them, so a damaged record never sends the queue
    /// round a retry loop, and its JSON is kept. Transcribing such a recording by hand keeps the damaged
    /// file in `replaced` before saving.
    func leftOutRecords(among recordingIDs: [String]) throws -> Set<String> {
        try ensureProjections()
        let indexed = try TranscriptIndex(url: database).recordingIDs()
        return Set(recordingIDs.filter { !indexed.contains($0) && FileManager.default.fileExists(atPath: file(for: $0).path) })
    }

    /// Which of `recordingIDs` have a saved record that does not decode now or is malformed, even if an
    /// index built before it was damaged still lists it. A recording with no saved record is not
    /// damaged; other read errors, such as file protection, throw.
    func damagedRecords(among recordingIDs: [String]) throws -> Set<String> {
        var damaged: Set<String> = []
        for id in recordingIDs {
            try Task.checkCancellation()
            do {
                _ = try snapshot(for: id)
            } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                damaged.insert(id)
            }
        }
        return damaged
    }

    public func autoTranscriptionStatus() throws -> AutoTranscriptionStatus {
        do {
            return try JSONDecoder().decode(AutoTranscriptionStatus.self, from: Data(contentsOf: queueStatusFile))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AutoTranscriptionStatus()
        }
    }

    func saveStatus(_ status: AutoTranscriptionStatus) throws {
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

    func updateQueuedCount(_ count: Int) throws {
        var status = try autoTranscriptionStatus()
        guard status.queuedCount != count else { return }
        status.queuedCount = count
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
    /// whose transcript is gone, or whose offsets no longer start a segment, is left out.
    public func searchMatches(_ phrase: String, limit: Int = 50) throws -> [TranscriptSearchMatch] {
        let hits = try search(phrase, limit: limit)
        var transcripts: [String: TranscriptSnapshot?] = [:]
        var matches: [TranscriptSearchMatch] = []
        for hit in hits {
            try Task.checkCancellation()
            if transcripts[hit.recordingID] == nil {
                // A malformed transcript is left out, as the rebuild leaves it out of the index.
                do {
                    transcripts[hit.recordingID] = try snapshot(for: hit.recordingID)
                } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                    transcripts[hit.recordingID] = .some(nil)
                }
            }
            guard let snapshot = transcripts[hit.recordingID] ?? nil else { continue }
            let segments = snapshot.transcript.segments(for: hit)
            guard !segments.isEmpty else { continue }
            matches.append(TranscriptSearchMatch(transcript: snapshot.transcript, segments: segments, version: snapshot.version))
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
        try invalidateProjections()
        let saved = SavedDailySummary(fingerprint: current.fingerprint, summary: summary)
        privacyChanged()
        defer { privacyChanged() }
        try JSONEncoder().encode(saved).write(to: summaryFile(current.day), options: .atomic)
        let index = try TranscriptIndex(url: database)
        try writeMarkdown(for: current.day, using: index)
        try stampContents.write(to: projectionStamp, options: .atomic)
        notifyObservers()
        return true
    }

    /// Recreate the SQLite database and the daily Markdown projections from the saved JSON.
    public func rebuild() throws {
        try Task.checkCancellation()
        try invalidateProjections()
        try removeIfExists(database)
        for suffix in ["-journal", "-wal", "-shm"] {
            try removeIfExists(database.deletingLastPathComponent().appending(path: database.lastPathComponent + suffix))
        }
        let index = try TranscriptIndex(url: database)
        try index.createSchema()
        var allDays: Set<String> = []
        var leftOutNames: [String] = []
        let files = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
        try index.beginUpdates()
        for url in files where url.pathExtension == "json" {
            try Task.checkCancellation()
            // A transcript saved before Keeper refused its offsets stays on disk as it is, but is left
            // out of the index and exports (so out of search, days and hand-offs) instead of failing
            // the whole rebuild.
            guard let transcript = try wellFormed(url) else {
                leftOutNames.append(url.lastPathComponent)
                continue
            }
            let days = days(in: transcript)
            try index.update(transcript, days: days)
            allDays.formUnion(days)
        }
        try index.commitUpdates()
        recordsLeftOut = leftOutNames.count
        let exported = try exportedDays()
        // A damaged record's days are unknown, and its day's Markdown may be the last readable copy of
        // its words: the first rebuild that leaves out a set of damaged records keeps every export in
        // `replaced/markdown` before any is rewritten, and while any record is left out none is
        // deleted. Exports rewritten after that (a later rebuild, a time-zone change) no longer hold
        // those words, so they are not kept again (`keptAllExports`).
        if !leftOutNames.isEmpty, try !keptAllExports(for: leftOutNames) {
            for day in exported { try keepMarkdown(markdown.appending(path: day + ".md"), damaged: leftOutNames) }
            try markKeptAllExports(for: leftOutNames)
        }
        for day in allDays {
            try Task.checkCancellation()
            try writeMarkdown(for: day, using: index)
        }
        if leftOutNames.isEmpty {
            for day in exported where !allDays.contains(day) {
                try removeIfExists(markdown.appending(path: day + ".md"))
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

    /// A saved transcript, or nil when it cannot be decoded or is malformed (`Transcript.isWellFormed`).
    /// Other read errors, such as a protected file, still throw.
    private func wellFormed(_ url: URL) throws -> Transcript? {
        try wellFormedSnapshot(url)?.transcript
    }

    private func wellFormedSnapshot(_ url: URL) throws -> TranscriptSnapshot? {
        do {
            return try decodeSnapshot(url)
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {
            return nil
        }
    }

    /// Reads a saved transcript and refuses one that is malformed, as `save` would have.
    private func decodeSnapshot(_ url: URL) throws -> TranscriptSnapshot {
        try decodeSnapshot(Data(contentsOf: url))
    }

    /// A record that cannot be decoded (truncated, a missing field) or is malformed counts as damaged
    /// (`fileReadCorruptFile`), so it is left out and counted, never fatal. Errors reading the file
    /// itself, such as file protection while the iPhone is locked, are not caught here and still throw.
    private func decodeSnapshot(_ data: Data) throws -> TranscriptSnapshot {
        let transcript: Transcript
        do {
            transcript = try JSONDecoder().decode(Transcript.self, from: data)
        } catch is DecodingError {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard transcript.isWellFormed else { throw CocoaError(.fileReadCorruptFile) }
        return TranscriptSnapshot(transcript: transcript, version: Self.version(of: data))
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
        try read(day, using: index).day
    }

    private func read(_ day: String, using index: TranscriptIndex) throws -> TranscriptDaySnapshot {
        var passages: [DailyPassage] = []
        var snapshots: [String: TranscriptSnapshot] = [:]
        for id in try index.recordings(for: day) {
            try Task.checkCancellation()
            // Left out, as the rebuild leaves it out, if an index made before still lists it.
            guard let snapshot = try wellFormedSnapshot(file(for: id)) else { continue }
            snapshots[id] = snapshot
            let transcript = snapshot.transcript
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
        let snapshot = try read(day, using: index)
        // A record the index lists that no longer decodes was damaged after the index was built: the
        // export about to be rewritten without it may be the last readable copy of its words. Kept
        // once per day and set of damaged records, however often the day is saved again.
        let damaged = Set(try index.recordings(for: day)).filter { snapshot.transcripts[$0] == nil }
        if !damaged.isEmpty { try keepMarkdown(destination, damaged: damaged.map { file(for: $0).lastPathComponent }) }
        let current = snapshot.day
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
