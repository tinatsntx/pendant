import Foundation

public struct RecordingRevision: Codable, Equatable, Sendable {
    public let start: Date
    public let duration: TimeInterval
    public let revision: String

    public init(start: Date, duration: TimeInterval, revision: String) {
        self.start = start
        self.duration = duration
        self.revision = revision
    }

    /// The pages a revision names, as Keeper writes it (`first:last:pageCount`, a recording's pages
    /// being contiguous, so `pageCount` is `last - first + 1`), or nil for any other form. A malformed
    /// revision names no pages, so it never blocks transcribing again.
    var pages: (first: UInt32, last: UInt32, count: UInt32)? {
        let parts = revision.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let first = UInt32(parts[0]), let last = UInt32(parts[1]), let count = UInt32(parts[2]),
              last >= first, UInt64(count) == UInt64(last) - UInt64(first) + 1 else { return nil }
        return (first, last, count)
    }

    /// Whether this revision holds fewer of the same recording's pages than `saved`: both well formed,
    /// the same first page, and an earlier last page.
    public func coversFewerPages(than saved: RecordingRevision) -> Bool {
        guard let new = pages, let old = saved.pages, new.first == old.first else { return false }
        return new.last < old.last
    }

    /// Whether this shorter revision comes from an incomplete read of `saved`'s pages rather than a
    /// confirmed regrouping: it covers fewer pages, and the scan it came from could not read a page in
    /// `saved`'s range (`unreadablePages`, the pages of the recording's session the scan reported a
    /// problem with), or did not say (nil). A transcript from an incomplete read must never replace the
    /// saved one; after a confirmed regrouping (a clean read, the recording now genuinely shorter) it may.
    public func isIncompleteRead(of saved: RecordingRevision, unreadablePages: [ClosedRange<UInt32>]?) -> Bool {
        guard coversFewerPages(than: saved), let old = saved.pages else { return false }
        guard let unreadablePages else { return true }
        return unreadablePages.contains { $0.lowerBound <= old.last && old.first <= $0.upperBound }
    }
}

public struct TranscriptionRecording: Sendable {
    public let id: String
    public let source: RecordingRevision
    let inICloudDrive: Bool
    let wallClockAt: (@Sendable (TimeInterval) -> Date)?
    /// The page clock's wall-clock bounds (`Recording.wallClockSpan`), saved with the transcript.
    let wallClockSpan: DateInterval?
    /// The archive audio the recording is made of, saved with the transcript (`Transcript.sourceAudio`).
    let sourceAudio: TranscriptAudioRange?
    /// The pages of the recording's session the scan that listed it reported a problem with, or nil
    /// when not known. Decides whether a shorter recording is an incomplete read or a confirmed
    /// regrouping (`RecordingRevision.isIncompleteRead`).
    public let unreadablePages: [ClosedRange<UInt32>]?

    public init(id: String, start: Date, duration: TimeInterval, revision: String, inICloudDrive: Bool = false,
                wallClockAt: (@Sendable (TimeInterval) -> Date)? = nil, wallClockSpan: DateInterval? = nil,
                sourceAudio: TranscriptAudioRange? = nil, unreadablePages: [ClosedRange<UInt32>]? = nil) {
        self.id = id
        self.unreadablePages = unreadablePages
        self.inICloudDrive = inICloudDrive
        self.source = RecordingRevision(start: start, duration: duration, revision: revision)
        self.wallClockAt = wallClockAt
        self.wallClockSpan = wallClockSpan
        self.sourceAudio = sourceAudio
    }
}

public struct AutoTranscriptionStatus: Codable, Equatable, Sendable {
    struct Cursor: Codable, Equatable, Sendable {
        let start: Date
        let id: String
    }
    struct Attempts: Codable, Equatable, Sendable {
        let revision: RecordingRevision
        let count: Int
    }
    // Optional so existing status files decode without a migration.
    var cursor: Cursor?
    var attempts: [String: Attempts]?
    public internal(set) var queuedCount = 0
    public internal(set) var lastRun: Date?
    public internal(set) var engineUnavailableReason: String?
    public internal(set) var lastFailure: String?
    /// Damaged saved transcript records the last run found: recordings it skipped because their own
    /// record is damaged, and records on a day it would have rewritten (by recording ID where the index
    /// knows it, otherwise by file name). Automatic transcription never replaces one or rewrites such a
    /// day; their JSON, Markdown and summaries are kept as they are.
    public internal(set) var damagedRecordIDs: [String]?
}

public enum TranscriptionWorkError: Error { case deadlineReached, alreadyRunning }

/// Cancel active export, recognition or summary work when the budget expires. The task
/// group joins its children, including any synchronous atomic commit already in progress.
public func withTranscriptionDeadline<T: Sendable>(
    _ deadline: Date, operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try Task.checkCancellation()
    let remaining = deadline.timeIntervalSinceNow
    guard remaining > 0 else { throw TranscriptionWorkError.deadlineReached }
    return try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: .seconds(remaining))
            throw TranscriptionWorkError.deadlineReached
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

public actor AutoTranscriptionQueue {
    private static let attemptLimit = 3
    private let store: TranscriptStore
    private let transcriber: any Transcriber
    private let unavailableReason: @Sendable () async throws -> String?
    private var running = false

    public init(store: TranscriptStore, transcriber: any Transcriber,
                unavailableReason: @escaping @Sendable () async throws -> String?) {
        self.store = store
        self.transcriber = transcriber
        self.unavailableReason = unavailableReason
    }

    /// Each entry describes one distinct recording in the same immutable index snapshot. A recording
    /// whose saved transcript was made from more of its pages than an incomplete read now shows is never
    /// queued (`RecordingRevision.isIncompleteRead`): a transcript is never replaced by one from fewer
    /// pages because some could not be read. After a confirmed regrouping it is queued, and the store
    /// keeps the fuller transcript's file when it is replaced. A recording whose saved record is damaged
    /// is skipped and reported, not retried (`TranscriptStore.damagedRecords`): every recording's saved
    /// record is checked, whatever its revision, so every damaged one is reported.
    public func pending(in recordings: [TranscriptionRecording]) async throws -> [TranscriptionRecording] {
        try await select(recordings).work
    }

    /// The work `pending` returns, and the recordings skipped because their saved record is damaged.
    private func select(_ recordings: [TranscriptionRecording]) async throws -> (work: [TranscriptionRecording], damaged: Set<String>) {
        let saved = try await store.indexedRevisions()
        let damaged = try await store.damagedRecords(among: recordings.map(\.id))
        let status = try await store.autoTranscriptionStatus()
        let eligible = recordings.filter { recording in
            guard !recording.inICloudDrive, saved[recording.id] != recording.source, !damaged.contains(recording.id) else { return false }
            if let old = saved[recording.id], recording.source.isIncompleteRead(of: old, unreadablePages: recording.unreadablePages) {
                return false
            }
            let prior = status.attempts?[recording.id]
            return prior?.revision != recording.source || (prior?.count ?? 0) < Self.attemptLimit
        }.sorted { ($0.source.start, $0.id) < ($1.source.start, $1.id) }
        guard let cursor = status.cursor,
              let split = eligible.firstIndex(where: { ($0.source.start, $0.id) > (cursor.start, cursor.id) })
        else { return (eligible, damaged) }
        return (Array(eligible[split...] + eligible[..<split]), damaged)
    }

    /// Refresh the displayed backlog after a sync, without starting recognition.
    @discardableResult
    public func refresh(_ recordings: [TranscriptionRecording]) async throws -> Int {
        let count = try await pending(in: recordings).count
        if !running { try await store.updateQueuedCount(count) }
        return count
    }

    public func needsCharging() async throws -> Bool {
        if try await store.autoTranscriptionStatus().queuedCount > 0 { return true }
        return try await !store.daysNeedingSummary().isEmpty
    }

    public func run(_ recordings: [TranscriptionRecording], deadline: Date,
                    exportWAV: @escaping @Sendable (String) async throws -> URL) async throws {
        guard !running else { throw TranscriptionWorkError.alreadyRunning }
        running = true
        defer { running = false }
        try await withTranscriptionDeadline(deadline) {
            try await self.process(recordings, exportWAV: exportWAV)
        }
    }

    /// A recording whose saved record turned out damaged: done for this run, not retried, reported.
    private func skip(_ id: String, asDamaged damaged: inout Set<String>, status: inout AutoTranscriptionStatus,
                      lastAttempt: Bool) {
        damaged.insert(id)
        status.damagedRecordIDs = damaged.sorted()
        status.attempts?[id] = nil
        if !lastAttempt { status.queuedCount -= 1 }
    }

    private func process(_ recordings: [TranscriptionRecording],
                         exportWAV: @Sendable (String) async throws -> URL) async throws {
        let (work, skipped) = try await select(recordings)
        var damaged = skipped
        var status = try await store.autoTranscriptionStatus()
        status.damagedRecordIDs = damaged.isEmpty ? nil : damaged.sorted()
        status.queuedCount = work.count
        status.lastRun = Date()
        status.engineUnavailableReason = nil
        if !work.isEmpty { status.lastFailure = nil }
        try await store.saveStatus(status)
        guard !work.isEmpty else { return }
        if let reason = try await unavailableReason() {
            status.engineUnavailableReason = reason
            try await store.saveStatus(status)
            return
        }

        for recording in work {
            try Task.checkCancellation()
            let prior = status.attempts?[recording.id]
            let count = (prior?.revision == recording.source ? prior?.count ?? 0 : 0) + 1
            status.cursor = .init(start: recording.source.start, id: recording.id)
            if status.attempts == nil { status.attempts = [:] }
            status.attempts?[recording.id] = .init(revision: recording.source, count: count)
            let lastAttempt = count >= Self.attemptLimit
            if lastAttempt { status.queuedCount -= 1 }
            // Persist rotation and charge the attempt before any slow call. Expiration
            // or process death can otherwise restart the same recording indefinitely.
            try await store.saveStatus(status)
            do {
                let previous: Transcript?
                switch try await store.savedRecord(for: recording.id) {
                case .missing: previous = nil
                case .readable(let transcript): previous = transcript
                case .damaged:
                    // Damaged since it was selected: skipped and reported, its JSON and Markdown untouched.
                    skip(recording.id, asDamaged: &damaged, status: &status, lastAttempt: lastAttempt)
                    try await store.saveStatus(status)
                    continue
                }
                // Saved meanwhile from the same pages, or from more pages than this incomplete read shows.
                if previous?.sourceRevision == recording.source
                    || previous?.sourceRevision.map({ recording.source.isIncompleteRead(of: $0, unreadablePages: recording.unreadablePages) }) == true {
                    status.attempts?[recording.id] = nil
                    if !lastAttempt { status.queuedCount -= 1 }
                    try await store.saveStatus(status)
                    continue
                }
                let url = try await exportWAV(recording.id)
                try Task.checkCancellation()
                let result = try await transcriber.transcribe(audioURL: url, recordingID: recording.id,
                                                              recordingStart: recording.source.start) { _ in }
                try Task.checkCancellation()
                switch result {
                case .transcribed(let transcript):
                    guard transcript.recordingID == recording.id, transcript.recordingStart == recording.source.start else {
                        throw CocoaError(.coderInvalidValue)
                    }
                    // Done for this run either way: saved, a fuller or newer transcript kept, or damage
                    // found (never written over automatically) and reported.
                    switch try await store.saveAutomatically(transcript, recording: recording, replacing: previous) {
                    case .damaged(let records) where records.contains(recording.id):
                        skip(recording.id, asDamaged: &damaged, status: &status, lastAttempt: lastAttempt)
                    case .damaged(let records):
                        // Another record on a day this one would rewrite is damaged: reported, and the
                        // attempt stays charged, so it is not transcribed again on every run.
                        damaged.formUnion(records)
                        status.damagedRecordIDs = damaged.sorted()
                        if !lastAttempt { status.queuedCount -= 1 }
                    case .saved, .kept:
                        status.attempts?[recording.id] = nil
                        if !lastAttempt { status.queuedCount -= 1 }
                    }
                case .unavailable(let reason):
                    status.engineUnavailableReason = reason
                    status.attempts?[recording.id] = prior
                    if lastAttempt { status.queuedCount += 1 }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                status.lastFailure = "\(recording.id): \(error.localizedDescription)"
            }
            try await store.saveStatus(status)
            if status.engineUnavailableReason != nil { return }
        }
    }
}
