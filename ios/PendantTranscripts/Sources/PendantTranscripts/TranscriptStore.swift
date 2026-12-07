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

/// A save or rebuild found damaged transcript records and changed nothing it could lose words by
/// changing. `records` names each one by recording ID where the index knows it, otherwise by its file
/// name.
public struct TranscriptDamage: Error, LocalizedError, Equatable, Sendable {
    public let records: [String]

    public static let message = "A transcript file is damaged, so Keeper left all transcripts as they were. Search may be out of date."
    public var errorDescription: String? { Self.message }
}

/// Use a single store per directory. JSON is authoritative. Markdown and the search index
/// are regenerated if a projection update was interrupted, unless a record is damaged
/// (`TranscriptDamage`): then they are left as they are.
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
    /// The record files the last rebuild found damaged: they cannot be decoded (a truncated file, a
    /// missing field) or no longer pass `Transcript.isWellFormed`. While any is, the rebuild changes
    /// nothing, and the store reads from the index and exports the last rebuild or save left.
    public private(set) var damagedRecordFiles: [String] = []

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

    /// `save`, for a manual save (`automatic` false) or automatic transcription (true).
    ///
    /// A day whose Markdown or summary the save would rewrite may still hold the words of a damaged
    /// record: its own saved record, or another the index lists on that day (`damage(on:)`). An
    /// automatic save then throws `TranscriptDamage` before anything is written. A manual save, the one
    /// escape hatch, first copies every such record and every day it may hold words on into a new
    /// recovery folder (`keepRecovery`), then writes.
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
        let data = try JSONEncoder().encode(transcript)
        let current = try ensureProjections(creatingIndex: !automatic)
        let index = try TranscriptIndex(url: database)
        let oldDays = try index.days(for: transcript.recordingID)
        let newDays = days(in: transcript)
        var damaged = try damage(on: oldDays.union(newDays), using: index)
        if previous?.damaged == true, !damaged.contains(where: { $0.file == target }) {
            damaged.append(try damagedRecord(target, id: transcript.recordingID, using: index))
        }
        try Task.checkCancellation()
        var preserved: Set<String> = []
        if !damaged.isEmpty {
            guard !automatic else { throw TranscriptDamage(records: damaged.map(\.name).sorted()) }
            preserved = try keepRecovery(damaged, naming: target)
        }
        try invalidateProjections()
        // At the authoritative write, before any projection work: a save whose projections then fail
        // has still changed the transcript.
        privacyChanged()
        defer { privacyChanged() }
        if let previous, !previous.damaged { try keepReplaced(previous.data, of: target) }
        try data.write(to: target, options: .atomic)
        // An error closes this connection and rolls back its transaction. The dirty
        // projection stamp remains absent so the next operation can replay the JSON.
        try index.beginUpdates()
        try index.update(transcript, days: newDays)
        try index.commitUpdates()
        // Its own words come from what was just written, not from a second read of the file.
        let written = [transcript.recordingID: TranscriptSnapshot(transcript: transcript, version: Self.version(of: data))]
        for day in oldDays.union(newDays).sorted() {
            try writeMarkdown(for: day, using: index, known: written, preserved: preserved)
        }
        // Projections left as they were because a rebuild found damage stay marked out of date, so
        // the next operation tries the rebuild again.
        if current { try stampContents.write(to: projectionStamp, options: .atomic) }
        notifyObservers()
        return transcript
    }

    /// The shared commit rule for every save, manual and automatic: a transcript is never replaced by
    /// one made from fewer of the recording's pages while the scan the new one came from could not read
    /// some of the saved one's pages, or cannot say (`unreadablePages` nil): throws
    /// `TranscriptSaveRefusal.fullerTranscriptKept`. A confirmed regrouping (the scan read every page the
    /// saved transcript covered, and the recording is now shorter) may replace it; the saved file is then
    /// returned to be kept in `replaced`. A damaged file is returned with `damaged` true. Nil when
    /// nothing needs keeping; a missing file is not damaged.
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

    private func keepReplaced(_ data: Data, of target: URL) throws {
        try FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        let name = target.deletingPathExtension().lastPathComponent + "-\(stamp)-\(UUID().uuidString).json"
        try data.write(to: replaced.appending(path: name), options: .atomic)
    }

    /// A saved record that is damaged, and the days whose Markdown or summary may still hold its words.
    struct DamagedRecord: Equatable, Sendable {
        let file: URL
        /// Its recording ID where the index knows it, otherwise its file name.
        let name: String
        /// The days the index lists it on; nil when the index does not list it, so it may be on any day.
        let days: Set<String>?
    }

    /// The damaged records whose words may be on any of `days`: each record the index lists on one of
    /// them that no longer decodes, and, after a rebuild that found damage, each damaged record the
    /// index does not list at all, which may be on any day.
    private func damage(on days: Set<String>, using index: TranscriptIndex) throws -> [DamagedRecord] {
        var found: [DamagedRecord] = []
        for day in days.sorted() {
            for id in try index.recordings(for: day) where !found.contains(where: { $0.name == id }) {
                try Task.checkCancellation()
                if try isDamaged(file(for: id)) { found.append(try damagedRecord(file(for: id), id: id, using: index)) }
            }
        }
        guard !damagedRecordFiles.isEmpty else { return found }
        let listed = Set(try index.recordingIDs().map { file(for: $0).lastPathComponent })
        for name in damagedRecordFiles where !listed.contains(name) {
            let url = records.appending(path: name)
            if try isDamaged(url) { found.append(DamagedRecord(file: url, name: name, days: nil)) }
        }
        return found
    }

    private func damagedRecord(_ url: URL, id: String, using index: TranscriptIndex) throws -> DamagedRecord {
        let listed = try index.recordingIDs().contains(id)
        return DamagedRecord(file: url, name: id, days: listed ? try index.days(for: id) : nil)
    }

    /// Whether a saved record exists and does not decode or is malformed. Other read errors throw.
    private func isDamaged(_ url: URL) throws -> Bool {
        do {
            _ = try decodeSnapshot(url)
            return false
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        }
    }

    /// The days with a Markdown export or a saved summary.
    private func storedDays() throws -> Set<String> {
        var days: Set<String> = []
        for (folder, suffix) in [(markdown, ".md"), (summaries, ".json")] {
            for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                let name = url.lastPathComponent
                guard name.hasSuffix(suffix) else { continue }
                let day = String(name.dropLast(suffix.count))
                if day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil { days.insert(day) }
            }
        }
        return days
    }

    /// Before a manual save writes anything over damage: copies each damaged record's file as it is,
    /// and the Markdown export and summary JSON of every day it may hold words on (every stored day
    /// when the index does not say), into a new folder, `replaced/<UTC time>-<record file>/`, laid out
    /// like the store. Every repair gets its own folder; nothing is compared or reused. Returns the
    /// days copied, which the save may then rewrite.
    private func keepRecovery(_ damaged: [DamagedRecord], naming target: URL) throws -> Set<String> {
        let all = try storedDays()
        let days = damaged.reduce(into: Set<String>()) { $0.formUnion($1.days ?? all) }
        let format = Self.formatter("yyyyMMdd'T'HHmmss.SSS'Z'", timeZone: .gmt)
        let stem = target.deletingPathExtension().lastPathComponent
        var folder = replaced.appending(path: format.string(from: Date()) + "-" + stem, directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: folder.path) {
            folder = replaced.appending(path: folder.lastPathComponent + "-" + UUID().uuidString, directoryHint: .isDirectory)
        }
        var copies: [(from: URL, to: URL)] = damaged.map { ($0.file, folder.appending(path: "recordings/" + $0.file.lastPathComponent)) }
        for day in days.sorted() {
            copies.append((markdown.appending(path: day + ".md"), folder.appending(path: "transcripts/" + day + ".md")))
            copies.append((summaryFile(day), folder.appending(path: "summaries/" + day + ".json")))
        }
        for copy in copies where FileManager.default.fileExists(atPath: copy.from.path) {
            try FileManager.default.createDirectory(at: copy.to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: copy.from, to: copy.to)
        }
        return days
    }

    /// The recovery folders kept by manual saves over damaged records (`keepRecovery`), oldest first.
    public func recoveryFolders() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: replaced.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: replaced, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// The saved transcripts replaced by a confirmed regrouping, which would otherwise have lost words,
    /// oldest name first.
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
        /// Not saved: the saved record is damaged, or a day the save would rewrite may hold the words
        /// of one (`TranscriptDamage.records`, recording IDs where known). Never done automatically.
        case damaged([String])
    }

    /// A manual transcription can complete while the queue is exporting or recognizing.
    /// Compare and save in one actor turn so the older operation cannot overwrite it. Never replaces a
    /// transcript made from more of the recording's pages (`RecordingRevision.coversFewerPages`), and
    /// never a damaged record, read as damaged, not missing, at every step, nor rewrites a day that may
    /// hold a damaged record's words.
    func saveAutomatically(_ input: Transcript, recording: TranscriptionRecording,
                           replacing previous: Transcript?) throws -> AutomaticSave {
        let current: Transcript?
        switch try savedRecord(for: recording.id) {
        case .damaged: return .damaged([recording.id])
        case .missing: current = nil
        case .readable(let transcript): current = transcript
        }
        guard current == previous else { return current?.sourceRevision == recording.source ? .saved : .kept }
        do {
            _ = try commit(input, sourceRevision: recording.source, wallClockAt: recording.wallClockAt,
                       wallClockSpan: recording.wallClockSpan, sourceAudio: recording.sourceAudio,
                       unreadablePages: recording.unreadablePages, automatic: true)
        } catch TranscriptSaveRefusal.fullerTranscriptKept {
            return .kept
        } catch let damage as TranscriptDamage {
            return .damaged(damage.records)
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

    /// Days with passages and no current summary, leaving out each day that may hold a damaged
    /// record's words: summary generation never rewrites one (`saveSummary`).
    public func daysNeedingSummary() throws -> [String] {
        try ensureProjections()
        let index = try TranscriptIndex(url: database)
        return try index.days(summarized: false).filter { try damage(on: [$0], using: index).isEmpty }
    }

    public func transcriptDay(_ day: String) throws -> TranscriptDay {
        guard day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        try ensureProjections()
        return try snapshot(day, using: TranscriptIndex(url: database))
    }

    /// A recording can grow while the model is generating. Commit only against the
    /// same passages, then project the atomic summary JSON into Markdown and SQLite. A day that may hold
    /// a damaged record's words (`damage(on:)`) is never rewritten: false, and nothing is written.
    @discardableResult
    func saveSummary(_ summary: DailySummary, for original: TranscriptDay) throws -> Bool {
        guard original.day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let projectionsCurrent = try ensureProjections()
        let index = try TranscriptIndex(url: database)
        let current = try snapshot(original.day, using: index)
        guard current.fingerprint == original.fingerprint, !current.passages.isEmpty else { return false }
        guard try damage(on: [current.day], using: index).isEmpty else { return false }
        try Task.checkCancellation()
        try invalidateProjections()
        let saved = SavedDailySummary(fingerprint: current.fingerprint, summary: summary)
        privacyChanged()
        defer { privacyChanged() }
        try JSONEncoder().encode(saved).write(to: summaryFile(current.day), options: .atomic)
        try writeMarkdown(for: current.day, using: index)
        if projectionsCurrent { try stampContents.write(to: projectionStamp, options: .atomic) }
        notifyObservers()
        return true
    }

    /// Recreate the SQLite database and the daily Markdown projections from the saved JSON.
    ///
    /// Every record is read before anything changes. If any is damaged (`damagedRecordFiles`), the
    /// rebuild changes nothing, no index row, Markdown export or summary, and throws `TranscriptDamage`.
    /// Otherwise every projection is written from the records as they were read.
    public func rebuild() throws {
        try Task.checkCancellation()
        var snapshots: [String: TranscriptSnapshot] = [:]
        var damaged: [String] = []
        let files = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for url in files {
            try Task.checkCancellation()
            if let snapshot = try wellFormedSnapshot(url) {
                snapshots[snapshot.transcript.recordingID] = snapshot
            } else {
                damaged.append(url.lastPathComponent)
            }
        }
        if damagedRecordFiles != damaged {
            damagedRecordFiles = damaged
            notifyObservers()
        }
        guard damaged.isEmpty else { throw TranscriptDamage(records: damaged) }
        try invalidateProjections()
        try removeIfExists(database)
        for suffix in ["-journal", "-wal", "-shm"] {
            try removeIfExists(database.deletingLastPathComponent().appending(path: database.lastPathComponent + suffix))
        }
        let index = try TranscriptIndex(url: database)
        try index.createSchema()
        var allDays: Set<String> = []
        try index.beginUpdates()
        for id in snapshots.keys.sorted() {
            try Task.checkCancellation()
            let transcript = snapshots[id]!.transcript
            let days = days(in: transcript)
            try index.update(transcript, days: days)
            allDays.formUnion(days)
        }
        try index.commitUpdates()
        // From the records as they were read, all readable: a record damaged while the rebuild runs
        // cannot take its words out of one day before they are written to another.
        for day in allDays.sorted() {
            try Task.checkCancellation()
            try writeMarkdown(for: day, using: index, known: snapshots)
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

    /// Rebuilds out-of-date projections. True when they are current. False when the rebuild found a
    /// damaged record and changed nothing: the store then reads from the index and exports the last
    /// rebuild or save left, and never marks them current. Without an index to read, the damage
    /// throws, unless `creatingIndex` (a manual save, the escape hatch), which starts an empty one.
    @discardableResult
    private func ensureProjections(creatingIndex: Bool = false) throws -> Bool {
        guard (try? Data(contentsOf: projectionStamp)) != stampContents
            || !FileManager.default.fileExists(atPath: database.path) else { return true }
        do {
            try rebuild()
            return true
        } catch let damage as TranscriptDamage {
            guard !FileManager.default.fileExists(atPath: database.path) else { return false }
            guard creatingIndex else { throw damage }
            try TranscriptIndex(url: database).createSchema()
            return false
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

    /// A saved transcript and its version, or nil when it cannot be decoded or is malformed
    /// (`Transcript.isWellFormed`). Other read errors, such as a protected file, still throw.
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

    /// A day's passages and summary, from the records the index lists on it: from `known` where it holds
    /// one, otherwise read from disk now.
    private func read(_ day: String, using index: TranscriptIndex,
                      known: [String: TranscriptSnapshot] = [:]) throws -> TranscriptDaySnapshot {
        var passages: [DailyPassage] = []
        var snapshots: [String: TranscriptSnapshot] = [:]
        for id in try index.recordings(for: day) {
            try Task.checkCancellation()
            // A record damaged since the index was built is left out of what is shown; no write uses
            // a day read without it (`writeMarkdown`).
            guard let snapshot = try known[id] ?? wellFormedSnapshot(file(for: id)) else { continue }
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

    /// Rewrites a day's Markdown export and summary from its records. The safety net under every
    /// write: a day that lists a record that no longer decodes is never rewritten, since its export and
    /// summary may be the last readable copy of those words, unless the caller copied them first
    /// (`preserved`, `keepRecovery`). It throws `TranscriptDamage` with nothing changed.
    private func writeMarkdown(for day: String, using index: TranscriptIndex, known: [String: TranscriptSnapshot] = [:],
                               preserved: Set<String> = []) throws {
        let destination = markdown.appending(path: day + ".md")
        let snapshot = try read(day, using: index, known: known)
        let damaged = try index.recordings(for: day).filter { snapshot.transcripts[$0] == nil }
        guard damaged.isEmpty || preserved.contains(day) else { throw TranscriptDamage(records: damaged.sorted()) }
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
