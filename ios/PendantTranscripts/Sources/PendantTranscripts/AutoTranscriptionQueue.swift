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
}

public struct TranscriptionRecording: Sendable {
    public let id: String
    public let source: RecordingRevision
    let inICloudDrive: Bool
    let wallClockAt: (@Sendable (TimeInterval) -> Date)?

    public init(id: String, start: Date, duration: TimeInterval, revision: String, inICloudDrive: Bool = false,
                wallClockAt: (@Sendable (TimeInterval) -> Date)? = nil) {
        self.id = id
        self.inICloudDrive = inICloudDrive
        self.source = RecordingRevision(start: start, duration: duration, revision: revision)
        self.wallClockAt = wallClockAt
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
    public static let minimumDurationKey = "keeper.transcription.minimumDurationSeconds"
    private static let attemptLimit = 3
    private let store: TranscriptStore
    private let transcriber: any Transcriber
    private let minimumDuration: @Sendable () -> TimeInterval
    private let unavailableReason: @Sendable () async throws -> String?
    private var running = false

    public init(store: TranscriptStore, transcriber: any Transcriber,
                minimumDuration: @escaping @Sendable () -> TimeInterval = { 0 },
                unavailableReason: @escaping @Sendable () async throws -> String?) {
        self.store = store
        self.transcriber = transcriber
        self.minimumDuration = minimumDuration
        self.unavailableReason = unavailableReason
    }

    /// Each entry describes one distinct recording in the same immutable index snapshot.
    public func pending(in recordings: [TranscriptionRecording]) async throws -> [TranscriptionRecording] {
        let saved = try await store.indexedRevisions()
        let status = try await store.autoTranscriptionStatus()
        let floor = max(0, minimumDuration())
        let eligible = recordings.filter { recording in
            guard !recording.inICloudDrive, recording.source.duration >= floor,
                  saved[recording.id] != recording.source else { return false }
            let prior = status.attempts?[recording.id]
            return prior?.revision != recording.source || (prior?.count ?? 0) < Self.attemptLimit
        }.sorted { ($0.source.start, $0.id) < ($1.source.start, $1.id) }
        guard let cursor = status.cursor,
              let split = eligible.firstIndex(where: { ($0.source.start, $0.id) > (cursor.start, cursor.id) })
        else { return eligible }
        return Array(eligible[split...] + eligible[..<split])
    }

    /// Refresh the displayed backlog after a sync, without starting recognition.
    @discardableResult
    public func refresh(_ recordings: [TranscriptionRecording]) async throws -> Int {
        let count = try await pending(in: recordings).count
        if !running { try await store.updateQueuedCount(count) }
        return count
    }

    public func needsCharging() async throws -> Bool {
        // After a write really failed because the disk was full, a charging run can't make progress, so
        // it asks for no wake until free space grows (#36). A rebuild that merely doesn't fit doesn't
        // count: saves on the index in place may still fit, so queued work still asks for a wake.
        if await store.isWaitingForSpace() { return false }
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

    private func process(_ recordings: [TranscriptionRecording],
                         exportWAV: @Sendable (String) async throws -> URL) async throws {
        let work = try await pending(in: recordings)
        var status = try await store.autoTranscriptionStatus()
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
                // A saved file that is damaged (not UTF-8, not JSON, or naming another recording) reads as
                // no transcript, so the new transcript replaces it after the store moves it aside. JSON this
                // build can't decode, or a file that can't be read now, throws and is never replaced.
                let previous = try await store.automaticRead(for: recording.id)
                if previous.transcript?.sourceRevision == recording.source {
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
                    let saved = try await store.saveAutomatically(transcript, recording: recording, replacing: previous)
                    status.attempts?[recording.id] = nil
                    if saved && !lastAttempt { status.queuedCount -= 1 }
                    if !saved && lastAttempt { status.queuedCount += 1 }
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
