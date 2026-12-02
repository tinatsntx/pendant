import CryptoKit
import Foundation

/// Use a single store per directory. JSON is authoritative. Markdown and the search index
/// are regenerated if a projection update was interrupted.
public actor TranscriptStore {
    private let records: URL
    private let markdown: URL
    private let database: URL
    private let projectionStamp: URL
    private let stampContents: Data
    private let queueStatusFile: URL
    private let dayFormat: DateFormatter
    private let timeFormat: DateFormatter

    public init(directory: URL, timeZone: TimeZone = .current) throws {
        guard directory.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        records = directory.appending(path: "recordings", directoryHint: .isDirectory)
        markdown = directory.appending(path: "transcripts", directoryHint: .isDirectory)
        database = directory.appending(path: "transcript-search.sqlite3")
        projectionStamp = directory.appending(path: ".transcript-projections")
        stampContents = Data(("2 " + timeZone.identifier).utf8)
        queueStatusFile = directory.appending(path: "auto-transcription.json")
        dayFormat = Self.formatter("yyyy-MM-dd", timeZone: timeZone)
        timeFormat = Self.formatter("HH:mm:ss", timeZone: timeZone)
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: markdown, withIntermediateDirectories: true)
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
        try ensureProjections()
        let index = try TranscriptIndex(url: database)
        let oldDays = try index.days(for: transcript.recordingID)
        let newDays = days(in: transcript)
        try Task.checkCancellation()
        try invalidateProjections()
        try data.write(to: file(for: transcript.recordingID), options: .atomic)
        // An error closes this connection and rolls back its transaction. The dirty
        // projection stamp remains absent so the next operation can replay the JSON.
        try index.beginUpdates()
        try index.update(transcript, days: newDays)
        try index.commitUpdates()
        for day in oldDays.union(newDays) {
            try writeMarkdown(for: day, using: index)
        }
        try stampContents.write(to: projectionStamp, options: .atomic)
        return transcript
    }

    public func transcript(for recordingID: String) throws -> Transcript? {
        let url = file(for: recordingID)
        do {
            return try decode(url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    func indexedRevisions() throws -> [String: RecordingRevision] {
        try ensureProjections()
        return try TranscriptIndex(url: database).revisions()
    }

    /// A manual transcription can complete while the queue is exporting or recognizing.
    /// Compare and save in one actor turn so the older operation cannot overwrite it.
    func saveAutomatically(_ input: Transcript, recording: TranscriptionRecording,
                           replacing previous: Transcript?) throws -> Bool {
        let current = try transcript(for: recording.id)
        guard current == previous else { return current?.sourceRevision == recording.source }
        try save(input, sourceRevision: recording.source, wallClockAt: recording.wallClockAt)
        return true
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
    }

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
        let files = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
        try index.beginUpdates()
        for url in files where url.pathExtension == "json" {
            try Task.checkCancellation()
            let transcript = try decode(url)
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

    private func decode(_ url: URL) throws -> Transcript {
        try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: url))
    }

    private func days(in transcript: Transcript) -> Set<String> {
        let dates = transcript.segments.map { transcript.startDate(for: $0) }
        return Set(dates.map { dayFormat.string(from: $0) })
    }

    private func writeMarkdown(for day: String, using index: TranscriptIndex) throws {
        let destination = markdown.appending(path: day + ".md")
        let ids = try index.recordings(for: day)
        if ids.isEmpty {
            try removeIfExists(destination)
            return
        }

        var paragraphs: [(date: Date, text: String)] = []
        for id in ids.sorted() {
            let transcript = try decode(file(for: id))
            for segment in transcript.segments {
                let date = transcript.startDate(for: segment)
                let text = segment.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                if dayFormat.string(from: date) == day, !text.isEmpty {
                    paragraphs.append((date, text))
                }
            }
        }
        paragraphs.sort { $0.date < $1.date }
        var document = "# \(day)\n"
        for paragraph in paragraphs {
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
